//! `traild` from start to stop: configuration, logs, the boot's files, the application and the
//! listener, with process signals and a watchdog for a listener that does not stop.

use std::collections::HashMap;
use std::io::Write as _;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, SystemTime};

use futures_util::future::BoxFuture;
use tokio::sync::mpsc;
use trail_base::{ContinuousRuntimeClock, OwnedTask, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_application::DaemonApplication;
use trail_host::paths::{TrailPaths, user_home};
use trail_host::{DaemonInfrastructureError, DaemonProcessDetachment, TerminationSignals, current_process_id};
use trail_logging::{Area, LogProcess, LogValue, Logger, add_log_file, install_platform_log};
use trail_remote::RemoteListenerControlling as _;

use super::{DaemonBootResources, DaemonComposition, TrailDaemonConfiguration};
use crate::transport::{
    DaemonHostTransport, DaemonHostTransportOptions, DaemonTerminationRequest, DaemonTransportFailure,
};

/// Builds the daemon that serves, once the boot's files are held.
pub type DaemonComposer =
    Box<dyn FnOnce(Arc<DaemonBootResources>, SharedClock) -> BoxFuture<'static, TrailResult<DaemonComposition>> + Send>;

static LOG: Logger = Logger::new(Area::Daemon, "bootstrap");

/// How long the listener may take to stop once the daemon has drained.
const LISTENER_TEARDOWN_GRACE: Duration = Duration::from_secs(10);

/// Why `traild` could not start or stop cleanly.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TrailDaemonRunFailure {
    Trail(TrailError),
    Infrastructure(DaemonInfrastructureError),
    Cancelled,
}

impl From<TrailError> for TrailDaemonRunFailure {
    fn from(error: TrailError) -> Self {
        Self::Trail(error)
    }
}

impl From<DaemonInfrastructureError> for TrailDaemonRunFailure {
    fn from(error: DaemonInfrastructureError) -> Self {
        Self::Infrastructure(error)
    }
}

pub struct TrailDaemonBootstrap;

impl TrailDaemonBootstrap {
    /// Runs `traild` and ends the process with `1` when it fails.
    pub async fn run_process(arguments: Vec<String>, environment: HashMap<String, String>) {
        install_platform_log(None);
        if let Err(failure) = Self::run(&arguments, &environment).await {
            let public_error = Self::normalize(&failure);
            LOG.error(
                "Daemon stopped with an error",
                &[
                    ("error.code", LogValue::public(public_error.code)),
                    ("message", LogValue::private(&public_error.message)),
                ],
            );
            Self::write_standard_error(&format!("traild: {}: {}\n", public_error.code.as_str(), public_error.message));
            Self::terminate_process(1);
        }
    }

    pub async fn run(arguments: &[String], environment: &HashMap<String, String>) -> Result<(), TrailDaemonRunFailure> {
        let composer: DaemonComposer =
            Box::new(|resources, clock| Box::pin(async move { DaemonComposition::compose(&resources, clock).await }));
        Self::run_with(arguments, environment, composer).await
    }

    /// [`Self::run`] with the daemon `composer` builds.
    pub async fn run_with(
        arguments: &[String],
        environment: &HashMap<String, String>,
        composer: DaemonComposer,
    ) -> Result<(), TrailDaemonRunFailure> {
        if !trail_host::daemon_transport_available() {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The Trail daemon does not run on this operating system.",
            )
            .into());
        }
        let home_directory = user_home().unwrap_or_else(|| PathBuf::from("/"));
        let configuration = TrailDaemonConfiguration::resolve(arguments, environment, &home_directory)?;
        add_log_file(
            LogProcess::Daemon,
            &configuration.data_directory,
            &TrailPaths::new(&configuration.data_directory).logs(),
        );
        let invoked = std::env::current_exe().ok().map(|path| path.display().to_string());
        LOG.notice(
            "Daemon starting",
            &[
                ("pid", LogValue::public(current_process_id())),
                (
                    "build",
                    LogValue::private(
                        trail_host::identity::current_build_identity().unwrap_or_else(|| "unknown".to_owned()),
                    ),
                ),
                ("home", LogValue::private(configuration.data_directory.display())),
                ("traild", LogValue::private(invoked.unwrap_or_else(|| "unknown".to_owned()))),
                ("managed", LogValue::public(configuration.managed_launch)),
                (
                    "os",
                    LogValue::private(
                        trail_host::operating_system_version_string().unwrap_or_else(|| "unknown".to_owned()),
                    ),
                ),
            ],
        );
        if configuration.bind_host != "127.0.0.1" {
            return Err(TrailError::new(
                TrailErrorCode::Forbidden,
                "The daemon must bind to the IPv4 loopback interface.",
            )
            .into());
        }
        DaemonProcessDetachment::detach_if_managed(configuration.managed_launch)?;
        let bind_port = configuration.bind_port;
        let resources = Arc::new(DaemonBootResources::prepare(configuration)?);
        let outcome = Self::serve(&resources, bind_port, composer).await;
        Self::report_cleanup(&resources.cleanup());
        outcome
    }

    async fn serve(
        resources: &Arc<DaemonBootResources>,
        bind_port: i64,
        composer: DaemonComposer,
    ) -> Result<(), TrailDaemonRunFailure> {
        let clock: SharedClock = ContinuousRuntimeClock::shared();
        // Alive until the listener returned: the application and everything that runs beside it.
        let composition = composer(resources.clone(), clock.clone()).await?;
        let application = composition.application.clone();
        let (termination_requests, termination_relay) = Self::relay_termination_signals(resources.clone());
        let exit_watchdog = Self::watch_listener_teardown(application.clone(), resources.clone(), clock.clone());

        let listening = resources.clone();
        let stopping = resources.clone();
        let restoring = composition.remote_access.clone();
        let restoring_sharing = composition.application.network_sharing().clone();
        let restoring_web_mirror = composition.application.web_mirror().clone();
        let stopping_web_mirror = restoring_web_mirror.clone();
        let stopping_remote = composition.remote_access.clone();
        let stopping_sharing = composition.application.network_sharing().clone();
        let transport = DaemonHostTransport::run(DaemonHostTransportOptions {
            application,
            operations: composition.operations.clone(),
            observation_channel: composition.observation_channel.clone(),
            token: resources.bearer_token.clone(),
            port: bind_port,
            maximum_web_socket_message_bytes: DaemonHostTransport::DEFAULT_MAXIMUM_WEB_SOCKET_MESSAGE_BYTES,
            logger: LOG,
            clock,
            termination_requests: Some(termination_requests),
            on_listening: Box::new(move |port| {
                Box::pin(async move {
                    listening
                        .publish_ready(i64::from(port), SystemTime::now())
                        .map_err(|error| DaemonTransportFailure::other("DaemonInfrastructureError", &error))?;
                    LOG.notice(
                        "Daemon listening",
                        &[("port", LogValue::public(port)), ("boot", LogValue::id(&listening.daemon_boot_id))],
                    );
                    // Remote access, network sharing and the web mirror left on come back once this daemon is ready.
                    tokio::spawn(async move {
                        if let Some(remote) = restoring {
                            remote.service.restore().await;
                        }
                    });
                    tokio::spawn(async move { restoring_sharing.restore().await });
                    tokio::spawn(async move { restoring_web_mirror.restore().await });
                    Ok(())
                })
            }),
            on_shutdown_requested: Box::new(move || {
                Box::pin(async move {
                    // The Runtime and the loopback listener are already down.
                    if let Some(remote) = stopping_remote {
                        remote.listener.stop().await;
                    }
                    stopping_sharing.stop_listening().await;
                    stopping_web_mirror.stop_listening().await;
                    Self::report_cleanup(&stopping.cleanup());
                    LOG.notice("Daemon stopped", &[]);
                })
            }),
        })
        .await;
        drop(exit_watchdog);
        drop(termination_relay);
        drop(composition);
        transport.map_err(TrailDaemonRunFailure::from)
    }

    /// The first SIGTERM or SIGINT asks for an orderly shutdown; a second one exits at once with
    /// `128 + signal` after cleaning the boot's files.
    fn relay_termination_signals(
        resources: Arc<DaemonBootResources>,
    ) -> (mpsc::UnboundedReceiver<DaemonTerminationRequest>, Option<OwnedTask<()>>) {
        let (requests, stream) = mpsc::unbounded_channel();
        let signals = match TerminationSignals::new() {
            Ok(signals) => signals,
            Err(error) => {
                LOG.error("Termination signals unavailable", &[("error", LogValue::error(&error))]);
                return (stream, None);
            }
        };
        let relay = OwnedTask::spawn(async move {
            let mut signals = signals;
            let mut forwarded = false;
            while let Some(signal) = signals.next().await {
                if !forwarded {
                    forwarded = true;
                    // The transport holds the receiver for as long as it can act on a request.
                    let _ = requests.send(DaemonTerminationRequest { signal: signal.name.to_owned() });
                    continue;
                }
                LOG.warning(
                    "Second termination signal during shutdown; exiting without draining",
                    &[("signal", LogValue::private(signal.name))],
                );
                Self::report_cleanup(&resources.cleanup());
                Self::terminate_process(128 + signal.number);
            }
        });
        (stream, Some(relay))
    }

    /// Once the daemon has drained, the listener has a grace period to stop; past it the process
    /// exits with `1`.
    fn watch_listener_teardown(
        application: Arc<DaemonApplication>,
        resources: Arc<DaemonBootResources>,
        clock: SharedClock,
    ) -> OwnedTask<()> {
        OwnedTask::spawn(async move {
            application.wait_until_shutdown_finished().await;
            clock.sleep_for(LISTENER_TEARDOWN_GRACE).await;
            LOG.error(
                "Listener did not stop after shutdown; exiting",
                &[("grace", LogValue::public(LISTENER_TEARDOWN_GRACE))],
            );
            Self::report_cleanup(&resources.cleanup());
            Self::terminate_process(1);
        })
    }

    fn normalize(failure: &TrailDaemonRunFailure) -> TrailError {
        match failure {
            TrailDaemonRunFailure::Trail(error) => error.clone(),
            TrailDaemonRunFailure::Cancelled => {
                TrailError::new(TrailErrorCode::Cancelled, "The Trail daemon was cancelled.")
            }
            TrailDaemonRunFailure::Infrastructure(_) => TrailError::new(
                TrailErrorCode::DaemonUnavailable,
                "The Trail daemon could not start or shut down cleanly.",
            )
            .cause(TrailErrorCode::Internal),
        }
    }

    fn report_cleanup(failures: &[String]) {
        if failures.is_empty() {
            return;
        }
        LOG.error(
            "Daemon boot resource cleanup completed with failures",
            &[("failures", LogValue::public(failures.len()))],
        );
    }

    fn write_standard_error(text: &str) {
        if let Err(error) = std::io::stderr().write_all(text.as_bytes()) {
            LOG.debug("Failed to write the daemon terminal error", &[("error.type", LogValue::error_type(&error))]);
        }
    }

    fn terminate_process(code: i32) -> ! {
        std::process::exit(code)
    }
}
