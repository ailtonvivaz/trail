//! Restarts the iPhone's `axauditd`: a frozen daemon only recovers by being killed, and launchd
//! reopens it. Order: confirmation (nothing runs without it), find the daemon in the process list by
//! its executable name, drop our connection (no goodbye: the daemon is frozen), SIGKILL, then poll
//! the handshake.

use std::sync::Arc;
use std::time::Duration;

use futures_util::future::BoxFuture;
use trail_base::{DeviceId, SharedClock, TrailError, TrailErrorCode, TrailResult, monotonic_deadline};
use trail_device::PhysicalDeviceDiagnostic;
use trail_ios_device_contracts::{
    IosDeviceCallKind, IosDeviceFailureContainment, IosDeviceFailureContext, IosDeviceServiceFailure,
    IosDeviceServices, IosDeviceSignal,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{ConfirmableEffect, ConfirmationRequest};

use crate::ios_device_remote_ax_session::IosDeviceRemoteAxSession;

static LOG: Logger = Logger::new(Area::Ios, "device-ax-restart");

/// What a restart of the phone's accessibility daemon came to.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct IosDeviceAccessibilityRestartResult {
    /// Whether the service answered a handshake again within the wait.
    pub recovered: bool,
    /// From the kill to the answer (or to the end of the wait).
    pub elapsed_milliseconds: i64,
}

pub type IosDeviceAccessibilityConfirm =
    Arc<dyn Fn(ConfirmationRequest) -> BoxFuture<'static, TrailResult<()>> + Send + Sync>;

pub struct IosDeviceAccessibilityServiceRestart {
    pub services: Arc<dyn IosDeviceServices>,
    pub remote_ax: Arc<IosDeviceRemoteAxSession>,
    pub clock: SharedClock,
    pub device_id: DeviceId,
    pub confirm: IosDeviceAccessibilityConfirm,
    pub generation_alive: Arc<dyn Fn() -> bool + Send + Sync>,
}

impl IosDeviceAccessibilityServiceRestart {
    pub const DAEMON_EXECUTABLE_NAME: &'static str = "axauditd";
    pub const POLL_INTERVAL: Duration = Duration::from_millis(250);
    pub const RECOVERY_TIMEOUT: Duration = Duration::from_secs(5);

    pub fn confirmation() -> ConfirmationRequest {
        ConfirmationRequest::new(
            ConfirmableEffect::ACCESSIBILITY_SERVICE_RESTART,
            "Kills the iPhone's accessibility daemon (axauditd); the screen reader and Accessibility Inspector \
             restart. The screen may be unreadable for a few seconds.",
        )
    }

    pub async fn restart(&self) -> TrailResult<IosDeviceAccessibilityRestartResult> {
        (self.confirm)(Self::confirmation()).await?;
        let processes = self.services.running_processes().await.map_err(|failure| self.device_error(&failure))?;
        let daemons: Vec<_> =
            processes.iter().filter(|process| Self::is_daemon(process.executable.as_deref())).collect();
        let [daemon] = daemons[..] else {
            LOG.debug(
                "accessibility daemon not unique in the process list",
                &[("count", LogValue::public(daemons.len()))],
            );
            let (message, reason) = if daemons.is_empty() {
                ("The iPhone's accessibility daemon is not in its process list.", "accessibility_daemon_not_found")
            } else {
                (
                    "The iPhone lists more than one accessibility daemon; Trail does not guess which to kill.",
                    "accessibility_daemon_ambiguous",
                )
            };
            return Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, message)
                .detail("reason", reason)
                .detail("deviceId", self.device_id.as_str()));
        };
        self.remote_ax.reset().await;
        let start = self.clock.now();
        self.services
            .signal_process(daemon.pid, IosDeviceSignal::Kill)
            .await
            .map_err(|failure| self.device_error(&failure))?;
        let deadline = monotonic_deadline(Self::RECOVERY_TIMEOUT, start);
        let mut recovered = false;
        loop {
            let before_sleep = self.clock.now();
            if before_sleep >= deadline {
                break;
            }
            let until_next_poll = Self::POLL_INTERVAL.min(Duration::from_nanos(deadline - before_sleep));
            self.clock.sleep_for(until_next_poll).await;
            let remaining = deadline.saturating_sub(self.clock.now());
            if remaining == 0 {
                break;
            }
            if self.remote_ax.service_responds(Some(Duration::from_nanos(remaining))).await {
                recovered = true;
                break;
            }
        }
        let elapsed = (self.clock.now().wrapping_sub(start) / 1_000_000) as i64;
        LOG.debug(
            "accessibility daemon restarted",
            &[("recovered", LogValue::public(recovered)), ("elapsedMs", LogValue::public(elapsed))],
        );
        Ok(IosDeviceAccessibilityRestartResult { recovered, elapsed_milliseconds: elapsed })
    }

    /// Structure only: the last path component of the executable is the daemon's name.
    pub fn is_daemon(executable: Option<&str>) -> bool {
        executable.and_then(|path| path.split('/').rfind(|part| !part.is_empty())) == Some(Self::DAEMON_EXECUTABLE_NAME)
    }

    fn device_error(&self, failure: &IosDeviceServiceFailure) -> TrailError {
        LOG.debug("accessibility restart device call failed", &[("error", LogValue::error(failure))]);
        IosDeviceFailureContainment::trail_error(
            failure,
            IosDeviceCallKind::Change,
            &self.device_id,
            (self.generation_alive)(),
            IosDeviceFailureContext::Other,
            PhysicalDeviceDiagnostic::OsVersionUnsupported,
            &[],
            None,
        )
    }
}
