//! The provider process: started when it is first needed, found again when it is already up,
//! replaced when it is another build, stopped with the daemon.

use std::io;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};

use async_trait::async_trait;
use trail_api::ClientKind;
use trail_base::{ContinuousRuntimeClock, TrailError, TrailErrorCode, TrailResult};
use trail_client::installation::{Side, build_identity_of};
use trail_client::lifecycle::{
    DaemonLifecycle, DaemonReplacing, SystemDaemonHealthChecker, SystemDaemonProcessLauncher, SystemDaemonReplacer,
    SystemProcessIdentityReader, TrailClientDaemonLifecycle,
};
use trail_client::observations::{
    ObservationOpening, TrailLiveConnection, TrailObservationStream, TrailObservationTopic,
};
use trail_client::wire::{
    ConnectionPool, DaemonEndpoint, DaemonSocket, DaemonWire, ForwardFailure, ForwardedAnswer, ForwardedRequest,
    SocketConnectFailure, TrailCallConfirmation, connect_socket,
};
use trail_client::{TrailClientConfiguration, TrailClientError, TrailClientResult};
use trail_logging::{Area, LogValue, Logger};

use crate::IosProviderConfiguration;

static LOG: Logger = Logger::new(Area::Daemon, "ios-provider");

/// The largest message a channel of the provider sends.
const MAXIMUM_SOCKET_MESSAGE_BYTES: usize = 16 * 1_024 * 1_024;
const STOP_TIMEOUT_NANOSECONDS: u64 = 2_000_000_000;

/// Who a passed-on call is for.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct IosProviderCall {
    pub client_name: Option<String>,
    /// The person confirmed taking the device from another agent.
    pub confirmed: bool,
}

fn locked<T>(state: &Mutex<T>) -> MutexGuard<'_, T> {
    state.lock().unwrap_or_else(PoisonError::into_inner)
}

pub struct IosProvider {
    lifecycle: Arc<dyn TrailClientDaemonLifecycle>,
    pool: Arc<ConnectionPool>,
    endpoint: Mutex<Option<DaemonEndpoint>>,
    /// One start at a time.
    starting: tokio::sync::Mutex<()>,
    live: Mutex<Weak<TrailLiveConnection>>,
    stopped: AtomicBool,
    configuration: Option<IosProviderConfiguration>,
    me: Weak<Self>,
}

impl IosProvider {
    pub fn new(configuration: IosProviderConfiguration) -> Arc<Self> {
        let client =
            TrailClientConfiguration::new(&configuration.data_directory, Some(configuration.executable.clone()));
        let lifecycle = DaemonLifecycle::with_dependencies(
            client,
            ContinuousRuntimeClock::shared(),
            Arc::new(SystemProcessIdentityReader),
            Arc::new(SystemDaemonProcessLauncher),
            Arc::new(SystemDaemonHealthChecker),
            Some(Arc::new(ProviderReplacer)),
            // The provider of another build, or of a daemon that died, is never kept.
            true,
        );
        Self::build(Arc::new(lifecycle), Some(configuration))
    }

    /// A provider whose process `lifecycle` finds.
    pub fn with_lifecycle(lifecycle: Arc<dyn TrailClientDaemonLifecycle>) -> Arc<Self> {
        Self::build(lifecycle, None)
    }

    fn build(
        lifecycle: Arc<dyn TrailClientDaemonLifecycle>,
        configuration: Option<IosProviderConfiguration>,
    ) -> Arc<Self> {
        Arc::new_cyclic(|me| Self {
            lifecycle,
            pool: Arc::default(),
            endpoint: Mutex::new(None),
            starting: tokio::sync::Mutex::new(()),
            live: Mutex::new(Weak::new()),
            stopped: AtomicBool::new(false),
            configuration,
            me: me.clone(),
        })
    }

    /// Whether the provider answered since it was last lost.
    pub fn is_running(&self) -> bool {
        locked(&self.endpoint).is_some()
    }

    async fn endpoint(&self) -> TrailResult<DaemonEndpoint> {
        if let Some(endpoint) = self.known_endpoint()? {
            return Ok(endpoint);
        }
        let _starting = self.starting.lock().await;
        if let Some(endpoint) = self.known_endpoint()? {
            return Ok(endpoint);
        }
        if let Some(configuration) = &self.configuration {
            share_captures(configuration).map_err(|error| {
                unavailable("The iOS provider's data folder could not be prepared.")
                    .detail("cause", error.kind().to_string())
            })?;
            if let Err(error) = share_settings(configuration) {
                // The provider still drives devices, with the settings it last had.
                LOG.warning("The iOS provider did not get the settings", &[("error", LogValue::error(&error))]);
            }
        }
        let state = self.lifecycle.ensure().await.map_err(|error| {
            LOG.warning("The iOS provider did not start", &[("error", LogValue::error(&error))]);
            let reason = error.detail_value("reason").unwrap_or("provider_start_failed").to_owned();
            unavailable("The iOS provider could not be started.").detail("reason", reason).cause(error.code)
        })?;
        LOG.debug("The iOS provider is ready", &[("pid", LogValue::public(state.endpoint.process_id))]);
        *locked(&self.endpoint) = Some(state.endpoint.clone());
        // It stopped meanwhile: nobody else would put this one down.
        if self.stopped.load(Ordering::SeqCst) {
            self.shut_down_process().await;
            return Err(stopped_error());
        }
        Ok(state.endpoint)
    }

    fn known_endpoint(&self) -> TrailResult<Option<DaemonEndpoint>> {
        if self.stopped.load(Ordering::SeqCst) {
            return Err(stopped_error());
        }
        Ok(locked(&self.endpoint).clone())
    }

    /// Forgets a provider that stopped answering, unless another one took its place.
    fn lost(&self, endpoint: &DaemonEndpoint) {
        let mut current = locked(&self.endpoint);
        if current.as_ref().is_some_and(|current| current.daemon_boot_id == endpoint.daemon_boot_id) {
            *current = None;
        }
    }

    /// Passes `request` on and returns the provider's answer, whatever its status. A provider that
    /// went away before the request reached it is started again, once.
    pub async fn forward(&self, request: ForwardedRequest, call: &IosProviderCall) -> TrailResult<ForwardedAnswer> {
        let mut retried = false;
        loop {
            let endpoint = self.endpoint().await?;
            let wire = DaemonWire::with_pool(endpoint.naming(call.client_name.clone()), self.pool.clone());
            let answer = TrailCallConfirmation::confirmed(call.confirmed, wire.forward(request.clone())).await;
            match answer {
                Ok(answer) if answer.status == 401 && !retried => self.lost(&endpoint),
                Ok(answer) => return Ok(answer),
                Err(ForwardFailure::Unsent(cause)) => {
                    LOG.debug("The iOS provider was not reached", &[("cause", LogValue::private(cause))]);
                    self.lost(&endpoint);
                    if retried {
                        return Err(unavailable("The iOS provider could not be reached."));
                    }
                }
                Err(ForwardFailure::Lost(cause)) => {
                    LOG.warning(
                        "The iOS provider stopped before answering",
                        &[("operation", LogValue::public(request.operation)), ("cause", LogValue::private(cause))],
                    );
                    self.lost(&endpoint);
                    // It may have acted: whoever asked reads the device before asking again.
                    return Err(unavailable("The iOS provider stopped before it answered.")
                        .retryable(false)
                        .detail("reason", "provider_lost"));
                }
            }
            retried = true;
        }
    }

    /// Opens the channel at `path`.
    pub async fn connect(&self, path: &str, call: &IosProviderCall) -> TrailResult<DaemonSocket> {
        let mut retried = false;
        loop {
            let endpoint = self.endpoint().await?;
            let naming = endpoint.naming(call.client_name.clone());
            let failure = match connect_socket(&naming, path, MAXIMUM_SOCKET_MESSAGE_BYTES).await {
                Ok(socket) => return Ok(socket),
                Err(failure) => failure,
            };
            LOG.debug(
                "A channel of the iOS provider did not open",
                &[("cause", LogValue::private(format!("{failure:?}")))],
            );
            if matches!(failure, SocketConnectFailure::Transport(_) | SocketConnectFailure::Status(401)) {
                self.lost(&endpoint);
                if !retried {
                    retried = true;
                    continue;
                }
            }
            return Err(unavailable("The iOS provider did not open the channel."));
        }
    }

    /// Observes a topic of the provider on one connection every observation shares. It reconnects,
    /// starting the provider again when it is gone.
    pub fn observe<V: Send + 'static>(&self, topic: TrailObservationTopic<V>) -> TrailObservationStream<V> {
        let mut live = locked(&self.live);
        let connection = live.upgrade().unwrap_or_else(|| {
            let provider = self.me.clone();
            let connection = Arc::new(TrailLiveConnection::new(
                ClientKind::Daemon,
                format!("ios-provider-{}", std::process::id()),
                Arc::new(move |factory, path| {
                    let provider = provider.clone();
                    Box::pin(async move {
                        let Some(provider) = provider.upgrade() else { return Err(stopped_error().into()) };
                        let endpoint = provider.endpoint().await.map_err(TrailClientError::from)?;
                        match factory.connect(&endpoint, path).await {
                            Ok(socket) => Ok(ObservationOpening { socket, endpoint }),
                            Err(error) => {
                                provider.lost(&endpoint);
                                Err(error)
                            }
                        }
                    })
                }),
            ));
            *live = Arc::downgrade(&connection);
            connection
        });
        drop(live);
        connection.stream(topic)
    }

    /// Stops the provider for good, when one runs. Nothing starts it again.
    pub async fn stop(&self) {
        if self.stopped.swap(true, Ordering::SeqCst) {
            return;
        }
        self.shut_down_process().await;
    }

    async fn shut_down_process(&self) {
        let Some(endpoint) = locked(&self.endpoint).take() else { return };
        if let Err(error) = SystemDaemonReplacer.request_shutdown(&endpoint, STOP_TIMEOUT_NANOSECONDS).await {
            LOG.warning("The iOS provider did not take the shutdown", &[("error", LogValue::error(&error))]);
        }
    }
}

fn unavailable(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::HostTransportUnavailable, message).retryable(true)
}

fn stopped_error() -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "The iOS provider stopped with the daemon.")
}

/// What the daemon keeps for every device, by the place both keep it in.
const SHARED_SETTINGS: [&str; 2] = ["devices/preferences.json", "capture-settings.json"];

/// Gives the provider about to start the daemon's settings: they are the daemon's to change.
fn share_settings(configuration: &IosProviderConfiguration) -> io::Result<()> {
    for file in SHARED_SETTINGS {
        let contents = match std::fs::read(configuration.settings.join(file)) {
            Ok(contents) => contents,
            // Never changed here, so the provider has the same defaults.
            Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
            Err(error) => return Err(error),
        };
        let destination = configuration.data_directory.join(file);
        if let Some(folder) = destination.parent() {
            create_private(folder)?;
        }
        write_private(&destination, &contents)?;
    }
    Ok(())
}

#[cfg(unix)]
fn write_private(file: &Path, contents: &[u8]) -> io::Result<()> {
    use std::io::Write as _;
    use std::os::unix::fs::OpenOptionsExt as _;
    let staging = file.with_extension("shared");
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create(true).truncate(true).mode(0o600).open(&staging)?.write_all(contents)?;
    std::fs::rename(staging, file)
}

/// The provider exists on a Mac only.
#[cfg(not(unix))]
fn write_private(_: &Path, _: &[u8]) -> io::Result<()> {
    Err(io::ErrorKind::Unsupported.into())
}

/// Points the provider's gallery at the daemon's, so a Capture is in one place whoever took it.
/// A folder already there is left as it is.
#[cfg(unix)]
fn share_captures(configuration: &IosProviderConfiguration) -> io::Result<()> {
    let link = configuration.data_directory.join("captures");
    create_private(&configuration.data_directory)?;
    create_private(&configuration.captures)?;
    match std::fs::symlink_metadata(&link) {
        Ok(_) => Ok(()),
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            std::os::unix::fs::symlink(&configuration.captures, &link)
        }
        Err(error) => Err(error),
    }
}

#[cfg(unix)]
fn create_private(folder: &Path) -> io::Result<()> {
    use std::os::unix::fs::DirBuilderExt as _;
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(folder)
}

/// The provider exists on a Mac only.
#[cfg(not(unix))]
fn create_private(_: &Path) -> io::Result<()> {
    Err(io::ErrorKind::Unsupported.into())
}

/// The provider exists on a Mac only.
#[cfg(not(unix))]
fn share_captures(_: &IosProviderConfiguration) -> io::Result<()> {
    Err(io::ErrorKind::Unsupported.into())
}

/// Compares the running provider with the one configured, never with this daemon.
struct ProviderReplacer;

#[async_trait]
impl DaemonReplacing for ProviderReplacer {
    fn expected_build_identity(&self, configured_executable: Option<&Path>) -> Option<String> {
        build_identity_of(configured_executable?)
    }

    fn client_side(&self, configured_executable: Option<&Path>, build_identity: Option<&str>) -> Side {
        let mut side = SystemDaemonReplacer.client_side(configured_executable, build_identity);
        side.executable = configured_executable.map(|path| path.to_string_lossy().into_owned());
        side
    }

    async fn request_shutdown(&self, endpoint: &DaemonEndpoint, timeout_nanoseconds: u64) -> TrailClientResult<()> {
        SystemDaemonReplacer.request_shutdown(endpoint, timeout_nanoseconds).await
    }

    fn terminate(&self, process_id: i32) {
        SystemDaemonReplacer.terminate(process_id);
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    #[test]
    fn the_provider_starts_with_the_settings_of_the_daemon() {
        let home = tempfile::tempdir().unwrap();
        let configuration = IosProviderConfiguration::new("traild-ios".into(), home.path());
        share_settings(&configuration).unwrap();
        assert!(!configuration.data_directory.exists(), "without settings there is nothing to give");

        std::fs::create_dir(home.path().join("devices")).unwrap();
        std::fs::write(home.path().join("devices/preferences.json"), "one").unwrap();
        share_settings(&configuration).unwrap();
        std::fs::write(home.path().join("devices/preferences.json"), "two").unwrap();
        share_settings(&configuration).unwrap();
        let folder = configuration.data_directory.join("devices");
        assert_eq!(std::fs::read_to_string(folder.join("preferences.json")).unwrap(), "two");
        assert_eq!(std::fs::read_dir(folder).unwrap().count(), 1);
    }
}
