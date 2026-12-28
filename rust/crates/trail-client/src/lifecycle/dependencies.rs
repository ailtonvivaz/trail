//! What the lifecycle asks of the host, behind traits so a test stands in for each.

use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;

use async_trait::async_trait;
use sysinfo::{Pid, ProcessRefreshKind, ProcessesToUpdate, Signal, System};
use trail_api::ProtocolVersion;
use trail_host::identity::{self, IdentityEvidence};
use trail_logging::{Area, LogValue, Logger};

use super::published_daemon;
use crate::installation::{
    Side, TrailProduct, TrailProductVersion, build_identity_of, current_executable, resolve_daemon_executable,
};
use crate::{DaemonEndpoint, DaemonWire, TrailClientError, TrailClientErrorCode, TrailClientResult};

static LOG: Logger = Logger::new(Area::Client, "daemon-launcher");

pub trait ProcessIdentityReading: Send + Sync {
    fn evidence(&self, process_id: i32, expected_start_identity: &str) -> IdentityEvidence;
}

#[derive(Debug, Clone, Copy, Default)]
pub struct SystemProcessIdentityReader;

impl ProcessIdentityReading for SystemProcessIdentityReader {
    fn evidence(&self, process_id: i32, expected_start_identity: &str) -> IdentityEvidence {
        match u32::try_from(process_id) {
            Ok(pid) if pid > 0 => identity::evidence(pid, expected_start_identity),
            _ => IdentityEvidence::MismatchProven,
        }
    }
}

#[async_trait]
pub trait DaemonHealthChecking: Send + Sync {
    async fn health(
        &self,
        endpoint: &DaemonEndpoint,
        timeout_nanoseconds: u64,
    ) -> TrailClientResult<trail_api::HealthResponse>;
}

#[derive(Debug, Clone, Copy, Default)]
pub struct SystemDaemonHealthChecker;

#[async_trait]
impl DaemonHealthChecking for SystemDaemonHealthChecker {
    async fn health(
        &self,
        endpoint: &DaemonEndpoint,
        timeout_nanoseconds: u64,
    ) -> TrailClientResult<trail_api::HealthResponse> {
        if timeout_nanoseconds == 0 {
            return Err(TrailClientError::new(TrailClientErrorCode::Timeout, "The daemon health deadline expired."));
        }
        DaemonWire::new(endpoint.clone()).with_timeout(budget(timeout_nanoseconds)).get_health().await
    }
}

fn budget(timeout_nanoseconds: u64) -> Duration {
    Duration::from_nanos(timeout_nanoseconds).max(Duration::from_millis(1))
}

/// Retires a daemon from another build so the client can start its own.
#[async_trait]
pub trait DaemonReplacing: Send + Sync {
    /// The identity of the traild this client starts; `None` when it cannot be read, in which case
    /// the running daemon is kept (the client could not start another anyway).
    fn expected_build_identity(&self, configured_executable: Option<&Path>) -> Option<String>;

    fn client_side(&self, configured_executable: Option<&Path>, build_identity: Option<&str>) -> Side {
        Side {
            product_version: Some(TrailProductVersion::current()),
            protocol_major: ProtocolVersion::CURRENT.major,
            protocol_minor: ProtocolVersion::CURRENT.minor,
            build_identity: build_identity.map(str::to_owned),
            executable: current_executable()
                .or_else(|| configured_executable.map(Path::to_path_buf))
                .map(|path| path.to_string_lossy().into_owned()),
        }
    }

    /// Asks the daemon to shut down, as `trail daemon stop` does. Best effort: the caller waits for
    /// the process to go either way.
    async fn request_shutdown(&self, endpoint: &DaemonEndpoint, timeout_nanoseconds: u64) -> TrailClientResult<()>;

    /// Stops the daemon only if it is idle. The daemon decides and closes admission in one step; for one
    /// that predates that request, the client reads its activity first. A replacer without this capability
    /// must decline.
    async fn request_retirement(&self, _endpoint: &DaemonEndpoint, _timeout_nanoseconds: u64) -> TrailClientResult<()> {
        Err(TrailClientError::new(
            TrailClientErrorCode::CapabilityUnavailable,
            "This client cannot request a safe daemon replacement.",
        ))
    }

    /// Ends a daemon that did not go after being asked. The caller has just proved the process
    /// identity.
    fn terminate(&self, process_id: i32);
}

#[derive(Debug, Clone, Copy, Default)]
pub struct SystemDaemonReplacer;

#[async_trait]
impl DaemonReplacing for SystemDaemonReplacer {
    fn expected_build_identity(&self, configured_executable: Option<&Path>) -> Option<String> {
        resolve_daemon_executable(configured_executable, current_executable().as_deref())
            .and_then(|executable| build_identity_of(&executable))
    }

    async fn request_shutdown(&self, endpoint: &DaemonEndpoint, timeout_nanoseconds: u64) -> TrailClientResult<()> {
        let wire = DaemonWire::new(endpoint.clone()).with_timeout(budget(timeout_nanoseconds));
        wire.shutdown_daemon().await.map(|_| ())
    }

    async fn request_retirement(&self, endpoint: &DaemonEndpoint, timeout_nanoseconds: u64) -> TrailClientResult<()> {
        let wire = DaemonWire::new(endpoint.clone()).with_timeout(budget(timeout_nanoseconds));
        if !published_daemon::retires_itself(endpoint.protocol_version) {
            return published_daemon::stop_if_idle(&wire, &endpoint.daemon_boot_id).await;
        }
        let response = wire.retire_daemon().await?;
        if !response.accepted || response.daemon_boot_id != endpoint.daemon_boot_id {
            return Err(TrailClientError::new(
                TrailClientErrorCode::ProtocolMismatch,
                "The registered daemon did not confirm its retirement.",
            ));
        }
        Ok(())
    }

    fn terminate(&self, process_id: i32) {
        let Ok(pid) = u32::try_from(process_id) else { return };
        if pid == 0 {
            return;
        }
        let pid = Pid::from_u32(pid);
        let mut system = System::new();
        system.refresh_processes_specifics(ProcessesToUpdate::Some(&[pid]), true, ProcessRefreshKind::nothing());
        let sent = system.process(pid).and_then(|process| {
            // Windows has no SIGTERM: ending the process is what it has.
            process.kill_with(Signal::Term).or_else(|| Some(process.kill()))
        });
        if sent != Some(true) {
            LOG.debug("The daemon being replaced could not be signalled.", &[("pid", LogValue::public(process_id))]);
        }
    }
}

#[async_trait]
pub trait DaemonProcessLaunching: Send + Sync {
    async fn launch(
        &self,
        configured_executable: Option<&Path>,
        data_directory: &Path,
        managed_by_client: bool,
        timeout_nanoseconds: u64,
    ) -> TrailClientResult<()>;
}

#[derive(Debug, Clone, Copy, Default)]
pub struct SystemDaemonProcessLauncher;

#[async_trait]
impl DaemonProcessLaunching for SystemDaemonProcessLauncher {
    async fn launch(
        &self,
        configured_executable: Option<&Path>,
        data_directory: &Path,
        managed_by_client: bool,
        timeout_nanoseconds: u64,
    ) -> TrailClientResult<()> {
        if timeout_nanoseconds == 0 {
            return Err(TrailClientError::new(TrailClientErrorCode::Timeout, "The daemon launch deadline expired."));
        }
        let unavailable = |message: &str| TrailClientError::new(TrailClientErrorCode::DaemonUnavailable, message);
        let not_executable = || {
            unavailable("The traild executable could not be found or is not executable.")
                .detail("reason", "daemon_executable_unavailable")
        };
        let executable: PathBuf = resolve_daemon_executable(configured_executable, current_executable().as_deref())
            .ok_or_else(|| unavailable("The traild executable location could not be resolved."))?;
        if !trail_host::process::is_executable_file(&executable) {
            return Err(not_executable());
        }
        if !managed_by_client {
            return Err(TrailClientError::new(
                TrailClientErrorCode::Internal,
                "The daemon environment could not be constructed.",
            ));
        }
        let mut command = trail_host::process::daemon_command(executable.as_os_str())
            .map(tokio::process::Command::from)
            .map_err(|error| {
                LOG.debug("The daemon's process could not be prepared.", &[("cause", LogValue::private(&error))]);
                unavailable("The Trail daemon process could not be started.")
                    .retryable(true)
                    .detail("reason", "daemon_spawn_failed")
            })?;
        command
            .env(TrailProduct::HOME_ENVIRONMENT_KEY, data_directory)
            .env("TRAIL_DAEMON_MANAGED", "1")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .kill_on_drop(false);
        let mut child = command.spawn().map_err(|error| {
            LOG.debug("traild could not be spawned.", &[("cause", LogValue::private(&error))]);
            if error.kind() == std::io::ErrorKind::PermissionDenied {
                return not_executable();
            }
            unavailable("The Trail daemon process could not be started.")
                .retryable(true)
                .detail("reason", "daemon_spawn_failed")
        })?;
        // Reaped here, so a long-lived client leaves no zombie behind.
        tokio::spawn(async move {
            match child.wait().await {
                Ok(_) => LOG.debug(
                    "The spawned Trail daemon process ended after launch acknowledgement.",
                    &[("reason", LogValue::public("daemon_process_terminated"))],
                ),
                Err(error) => LOG.debug("The daemon process was not reaped.", &[("cause", LogValue::private(&error))]),
            }
        });
        Ok(())
    }
}
