//! The seams a scrcpy session is built from: where the server artifact comes from, how its process
//! starts and how its sockets open.

use std::sync::Arc;

use async_trait::async_trait;
use futures_util::future::BoxFuture;
use trail_android::command::{CommandResult, SharedCommandRunner, SubprocessRunner};
use trail_base::{SharedClock, TrailError, TrailErrorCode, TrailResult};

use super::android_scrcpy_process::{
    AndroidScrcpyCleanupReport, AndroidScrcpyLaunchConfiguration, AndroidScrcpyProcessLease,
};
use super::android_scrcpy_server_artifact::{AndroidScrcpyServerArtifact, AndroidScrcpyServerArtifactError};
use super::android_scrcpy_source_error::AndroidScrcpySourceError;
use super::android_scrcpy_tunnel::{AndroidScrcpyAdbTunnel, AndroidScrcpyTunnel};
use super::android_stream_process::{AndroidStreamProcessExecuting, AndroidStreamSubprocessExecutor};

#[async_trait]
pub trait AndroidScrcpyProcessLeasing: Send + Sync {
    async fn wait_for_exit(&self) -> TrailResult<CommandResult>;
    async fn stop(&self) -> AndroidScrcpyCleanupReport;
    async fn recover_absence(&self, guest_serial: Option<String>) -> AndroidScrcpyCleanupReport;
}

#[async_trait]
impl AndroidScrcpyProcessLeasing for AndroidScrcpyProcessLease {
    async fn wait_for_exit(&self) -> TrailResult<CommandResult> {
        AndroidScrcpyProcessLease::wait_for_exit(self).await?.map_err(|error| {
            TrailError::new(TrailErrorCode::HostTransportUnavailable, error.to_string()).retryable(true)
        })
    }

    async fn stop(&self) -> AndroidScrcpyCleanupReport {
        AndroidScrcpyProcessLease::stop(self).await
    }

    async fn recover_absence(&self, guest_serial: Option<String>) -> AndroidScrcpyCleanupReport {
        AndroidScrcpyProcessLease::recover_absence(self, guest_serial).await
    }
}

pub type AndroidScrcpyArtifactProvider = Arc<
    dyn Fn() -> BoxFuture<'static, Result<AndroidScrcpyServerArtifact, AndroidScrcpyServerArtifactError>>
        + Send
        + Sync,
>;
pub type AndroidScrcpyProcessFactory = Arc<
    dyn Fn(
            AndroidScrcpyLaunchConfiguration,
        ) -> BoxFuture<'static, Result<Arc<dyn AndroidScrcpyProcessLeasing>, AndroidScrcpySourceError>>
        + Send
        + Sync,
>;
/// Takes the serial and the socket name.
pub type AndroidScrcpyTunnelFactory = Arc<
    dyn Fn(String, String) -> BoxFuture<'static, Result<Arc<dyn AndroidScrcpyTunnel>, AndroidScrcpySourceError>>
        + Send
        + Sync,
>;

/// scrcpy through adb: the server pushed and run by `adb`, its sockets through the adb server.
pub fn adb_process_factory(clock: SharedClock) -> AndroidScrcpyProcessFactory {
    let commands: SharedCommandRunner = Arc::new(SubprocessRunner);
    let processes: Arc<dyn AndroidStreamProcessExecuting> = Arc::new(AndroidStreamSubprocessExecutor);
    process_factory(commands, processes, clock)
}

pub fn process_factory(
    commands: SharedCommandRunner,
    processes: Arc<dyn AndroidStreamProcessExecuting>,
    clock: SharedClock,
) -> AndroidScrcpyProcessFactory {
    Arc::new(move |configuration| {
        let (commands, processes, clock) = (commands.clone(), processes.clone(), clock.clone());
        Box::pin(async move {
            let lease = AndroidScrcpyProcessLease::start(configuration, commands, processes.as_ref(), clock).await?;
            Ok(Arc::new(lease) as Arc<dyn AndroidScrcpyProcessLeasing>)
        })
    })
}

pub fn adb_tunnel_factory(clock: SharedClock) -> AndroidScrcpyTunnelFactory {
    Arc::new(move |serial, socket_name| {
        let tunnel = AndroidScrcpyAdbTunnel::new(serial, socket_name, clock.clone());
        Box::pin(async move { Ok(Arc::new(tunnel) as Arc<dyn AndroidScrcpyTunnel>) })
    })
}
