//! Restarting a device without ending its Session.

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::DeviceSessionConnection;

use crate::DeviceRestartResult;

/// A Session connection that restarts its device without ending the Session: the generation, its
/// long leases (the screen stream among them) and the platform's host-side channels live through the
/// reboot, so the mirror shows the boot. While the device boots, what needs the guest answers
/// `device_not_ready` (`reason=device_restarting`); the Session's own health checks hold.
///
/// A platform whose restart ends what the Session holds does not conform: the Runtime retires the
/// Session first and restarts the device cold.
#[async_trait]
pub trait DeviceRestartInSessionConnection: DeviceSessionConnection {
    /// Reboots the device and returns once the new boot is ready, with the Session still alive. A
    /// failure leaves the Session to fail its next ping if it can no longer serve.
    async fn restart_in_session(&self) -> TrailResult<DeviceRestartResult>;
}

/// The errors of a device that reboots inside its Session.
pub trait DeviceRestartErrors: Sized {
    /// The `reason` detail of an operation refused while the device reboots inside its Session.
    const DEVICE_RESTARTING_REASON: &'static str = "device_restarting";

    /// An operation that needs the guest, refused while the device reboots inside its Session.
    fn device_restarting(capability: &str) -> Self;
}

impl DeviceRestartErrors for TrailError {
    fn device_restarting(capability: &str) -> Self {
        TrailError::new(
            TrailErrorCode::DeviceNotReady,
            "The device is restarting; this works again once it has booted.",
        )
        .retryable(true)
        .detail("reason", Self::DEVICE_RESTARTING_REASON)
        .detail("capability", capability)
    }
}
