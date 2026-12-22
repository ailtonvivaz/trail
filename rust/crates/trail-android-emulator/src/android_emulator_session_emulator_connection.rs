//! The Session's single gRPC connection to its Emulator, and where the Tools find it.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, LazyLock, Mutex, MutexGuard, PoisonError};

use trail_android::emulator::endpoint::{self, ControlEndpoint, DiscoveryHost};
use trail_android_control::AndroidEmulatorConnection;
use trail_android_runner::AndroidRunnerSessionCleanup;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::GenerationToken;

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every critical section here leaves the state whole, so a panic elsewhere cannot corrupt it.
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// The directory the Emulator writes its discovery files to on this host; `None` without a home
/// folder.
pub fn emulator_discovery_directory() -> Option<PathBuf> {
    let home = trail_host::paths::user_home()?;
    Some(endpoint::discovery_directory(DiscoveryHost::current(), &|name| std::env::var(name).ok(), &home))
}

/// The endpoint of the live Emulator adb names `serial`, from its discovery file; `None` for a
/// serial that names no Emulator console or an Emulator that wrote no file.
pub fn emulator_control_endpoint(serial: &str) -> Option<ControlEndpoint> {
    let directory = emulator_discovery_directory()?;
    endpoint::endpoint_for_serial(serial, &directory, &endpoint::process_is_alive)
}

/// Opens the connection on first use.
pub type AndroidEmulatorSessionEmulatorConnectionOpen =
    Box<dyn Fn() -> TrailResult<AndroidEmulatorConnection> + Send + Sync>;

#[derive(Default)]
struct State {
    connection: Option<Arc<AndroidEmulatorConnection>>,
    closed: bool,
}

/// The Session's single gRPC connection to its Emulator, opened on first use and closed by the
/// Session's teardown (after the screen stream that rides it). Every Session consumer of the
/// Emulator's gRPC (fold, sensors, and later the stream, screenshot and input) asks here, so one
/// device has one connection.
///
/// The endpoint is read once: a reboot (`adb reboot`) keeps the Emulator process, its port and its
/// token; a new Emulator process ends this generation anyway.
pub struct AndroidEmulatorSessionEmulatorConnection {
    open: AndroidEmulatorSessionEmulatorConnectionOpen,
    state: Mutex<State>,
}

impl AndroidEmulatorSessionEmulatorConnection {
    pub fn new(open: impl Fn() -> TrailResult<AndroidEmulatorConnection> + Send + Sync + 'static) -> Self {
        Self { open: Box::new(open), state: Mutex::default() }
    }

    /// The connection of the Emulator ADB names `serial`, located through its discovery file.
    pub fn for_serial(serial: impl Into<String>) -> Self {
        Self::for_serial_in(serial, emulator_discovery_directory())
    }

    /// [`Self::for_serial`] with the discovery files read from `discovery_directory`.
    pub fn for_serial_in(serial: impl Into<String>, discovery_directory: Option<PathBuf>) -> Self {
        let serial = serial.into();
        Self::new(move || {
            let found = discovery_directory
                .as_deref()
                .and_then(|directory| endpoint::endpoint_for_serial(&serial, directory, &endpoint::process_is_alive));
            let Some(endpoint) = found else {
                return Err(TrailError::new(
                    TrailErrorCode::CapabilityUnavailable,
                    "The Android Emulator's control endpoint was not found. Restart the device from Trail.",
                )
                .detail("reason", "emulator_control_endpoint_unavailable")
                .detail("serial", serial.as_str()));
            };
            AndroidEmulatorConnection::new(&endpoint)
        })
    }

    /// The open connection, opening it on the first call. A failure to open is not cached: the
    /// next call tries again (each consumer decides whether its own failure is permanent).
    pub fn connection(&self) -> TrailResult<Arc<AndroidEmulatorConnection>> {
        let mut state = locked(&self.state);
        if state.closed {
            return Err(TrailError::new(
                TrailErrorCode::RunnerUnavailable,
                "The Android Emulator Session is shutting down.",
            ));
        }
        if let Some(connection) = &state.connection {
            return Ok(connection.clone());
        }
        let made = Arc::new((self.open)()?);
        state.connection = Some(made.clone());
        Ok(made)
    }

    /// Closes the connection if one was opened; later `connection()` calls fail. Idempotent.
    pub async fn close(&self) {
        let connection = {
            let mut state = locked(&self.state);
            state.closed = true;
            state.connection.take()
        };
        if let Some(connection) = connection {
            connection.close().await;
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct Key {
    device_id: DeviceId,
    generation: u64,
}

/// The open Session connections of this process, by device and generation, so the Tools (camera
/// scene, GPS) ride the Session's connection instead of opening their own. The adapter registers a
/// generation's connection at setup and removes it at teardown.
#[derive(Default)]
pub struct AndroidEmulatorSessionConnections {
    connections: Mutex<HashMap<Key, Arc<AndroidEmulatorSessionEmulatorConnection>>>,
}

static PROCESS: LazyLock<Arc<AndroidEmulatorSessionConnections>> = LazyLock::new(Arc::default);

impl AndroidEmulatorSessionConnections {
    pub fn new() -> Self {
        Self::default()
    }

    /// The adapter and the Tools of one daemon share this one.
    pub fn process() -> Arc<Self> {
        PROCESS.clone()
    }

    pub fn register(
        &self,
        connection: Arc<AndroidEmulatorSessionEmulatorConnection>,
        device_id: &DeviceId,
        generation: u64,
    ) {
        locked(&self.connections).insert(Key { device_id: device_id.clone(), generation }, connection);
    }

    pub fn unregister(&self, device_id: &DeviceId, generation: u64) {
        locked(&self.connections).remove(&Key { device_id: device_id.clone(), generation });
    }

    pub fn connection(
        &self,
        device_id: &DeviceId,
        generation: u64,
    ) -> Option<Arc<AndroidEmulatorSessionEmulatorConnection>> {
        locked(&self.connections).get(&Key { device_id: device_id.clone(), generation }).cloned()
    }
}

/// The generation's Emulator connection, attached to the Runner cleanup of the same generation.
pub trait AndroidEmulatorConnectionAttaching {
    /// The generation's gRPC connection to the Emulator, published in `registry` for the tools.
    /// Cleanup unregisters and closes it after the screen stream, which rides it, has shut down.
    fn attach_emulator_connection(
        &self,
        connection: Arc<AndroidEmulatorSessionEmulatorConnection>,
        registry: Arc<AndroidEmulatorSessionConnections>,
        token: &GenerationToken,
    ) -> bool;
}

impl AndroidEmulatorConnectionAttaching for AndroidRunnerSessionCleanup {
    fn attach_emulator_connection(
        &self,
        connection: Arc<AndroidEmulatorSessionEmulatorConnection>,
        registry: Arc<AndroidEmulatorSessionConnections>,
        token: &GenerationToken,
    ) -> bool {
        let device_id = token.device_id.clone();
        let generation = token.ordinal;
        let (closed, unregistered) = (connection.clone(), registry.clone());
        let accepted = self.attach_host_resource(move || async move {
            unregistered.unregister(&device_id, generation);
            closed.close().await;
        });
        if !accepted {
            return false;
        }
        registry.register(connection, &token.device_id, token.ordinal);
        true
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::time::Duration;

    use trail_android_runner::{
        AndroidRunnerGenerationState, AndroidRunnerProcessSupervisor, AndroidSubprocessRunnerProcessExecutor,
    };
    use trail_base::DeviceNamespace;
    use trail_base::testing::FakeRuntimeClock;

    use super::*;
    use crate::test_support::LockedADBExecutor;

    fn endpoint(token: Option<&str>) -> ControlEndpoint {
        ControlEndpoint {
            process_id: 1,
            avd_name: if token.is_some() { "Nowhere" } else { "Studio" }.to_owned(),
            port: if token.is_some() { 1 } else { 8554 },
            token: token.map(str::to_owned),
            avd_directory: None,
            arguments: Vec::new(),
            console_port: None,
        }
    }

    #[tokio::test]
    async fn opens_once_on_first_use_and_every_consumer_shares_it() {
        let opened = Arc::new(AtomicUsize::new(0));
        let counted = opened.clone();
        let owner = AndroidEmulatorSessionEmulatorConnection::new(move || {
            counted.fetch_add(1, Ordering::SeqCst);
            AndroidEmulatorConnection::new(&endpoint(Some("t")))
        });
        assert_eq!(opened.load(Ordering::SeqCst), 0, "Nothing connects until a consumer asks.");
        let first = owner.connection().unwrap();
        let second = owner.connection().unwrap();
        assert!(Arc::ptr_eq(&first, &second));
        assert_eq!(opened.load(Ordering::SeqCst), 1);
        owner.close().await;
    }

    #[tokio::test]
    async fn a_failed_open_is_retried_by_the_next_consumer_and_close_ends_later_use() {
        let attempts = Arc::new(AtomicUsize::new(0));
        let counted = attempts.clone();
        let owner = AndroidEmulatorSessionEmulatorConnection::new(move || {
            if counted.fetch_add(1, Ordering::SeqCst) == 0 {
                return Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "no endpoint yet"));
            }
            AndroidEmulatorConnection::new(&endpoint(Some("t")))
        });
        assert!(owner.connection().is_err());
        owner.connection().unwrap();
        owner.close().await;
        owner.close().await;
        assert!(owner.connection().is_err());
        assert_eq!(attempts.load(Ordering::SeqCst), 2);
    }

    #[tokio::test]
    async fn an_emulator_trail_did_not_start_cannot_be_opened() {
        let owner = AndroidEmulatorSessionEmulatorConnection::new(|| AndroidEmulatorConnection::new(&endpoint(None)));
        let error = owner.connection().err().expect("capability_unavailable");
        assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
        assert!(error.details.iter().any(|detail| detail.value == "emulator_control_token_unavailable"));
    }

    #[tokio::test]
    async fn a_missing_discovery_file_is_capability_unavailable_naming_the_serial() {
        let directory = tempfile::tempdir().unwrap();
        let owner = AndroidEmulatorSessionEmulatorConnection::for_serial_in(
            "emulator-5554",
            Some(directory.path().to_path_buf()),
        );
        let error = owner.connection().err().expect("capability_unavailable");
        assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
        assert_eq!(error.detail_value("reason"), Some("emulator_control_endpoint_unavailable"));
        assert_eq!(error.detail_value("serial"), Some("emulator-5554"));
    }

    #[tokio::test]
    async fn a_generation_publishes_its_connection_for_the_tools_and_withdraws_it_at_teardown() {
        let device_id = DeviceId::new(DeviceNamespace::AndroidEmulator, "Pixel_API_36").unwrap();
        let token = GenerationToken {
            daemon_boot_id: "daemon-registry".into(),
            device_id: device_id.clone(),
            boot_identity: "12345678-1234-4234-8234-123456789abc".into(),
            ordinal: 7,
            session_id: "session-registry".into(),
        };
        let runner: trail_android::command::SharedCommandRunner = Arc::new(LockedADBExecutor::default());
        let supervisor = AndroidRunnerProcessSupervisor::new(
            Arc::new(AndroidSubprocessRunnerProcessExecutor::new(runner.clone())),
            runner,
            Arc::new(FakeRuntimeClock::new(0)),
        );
        let cleanup = AndroidRunnerSessionCleanup::new(
            "adb",
            "emulator-5554",
            token.clone(),
            Arc::new(supervisor),
            Arc::new(AndroidRunnerGenerationState::new("Android Emulator")),
            Duration::from_secs(1),
        );
        let registry = Arc::new(AndroidEmulatorSessionConnections::new());
        let owner = Arc::new(AndroidEmulatorSessionEmulatorConnection::new(|| {
            AndroidEmulatorConnection::new(&endpoint(Some("t")))
        }));
        assert!(cleanup.attach_emulator_connection(owner.clone(), registry.clone(), &token));
        assert!(Arc::ptr_eq(&registry.connection(&device_id, 7).unwrap(), &owner));
        assert!(registry.connection(&device_id, 6).is_none());
        cleanup.run().await;
        assert!(registry.connection(&device_id, 7).is_none());
        assert!(owner.connection().is_err());
    }
}
