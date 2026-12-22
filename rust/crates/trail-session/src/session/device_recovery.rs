//! Recovery an adapter can demand when it proves a started device unusable in a way that only a
//! lifecycle restart heals (an iOS Simulator booted without its display, for instance).
//!
//! The adapter stays the only judge of device health; the coordinator only reads this contract,
//! so CLI, MCP and the desktop heal the same way through `RuntimeCoordinator::open_session`.

use trail_base::{DeviceId, TrailError, TrailErrorCode};

pub struct DeviceRecovery;

impl DeviceRecovery {
    pub(crate) const DETAIL_KEY: &'static str = "recovery";
    pub(crate) const RESTART_VALUE: &'static str = "restart_device";

    /// A retryable `device_not_ready` that asks the coordinator to restart the device once.
    pub fn restart_required(message: impl Into<String>, device_id: &DeviceId, cause: impl Into<String>) -> TrailError {
        TrailError::new(TrailErrorCode::DeviceNotReady, message)
            .retryable(true)
            .detail("deviceId", device_id.as_str())
            .detail("cause", cause)
            .detail(Self::DETAIL_KEY, Self::RESTART_VALUE)
    }

    pub fn requires_restart(error: &TrailError) -> bool {
        error.code == TrailErrorCode::DeviceNotReady
            && error.details.iter().any(|detail| detail.key == Self::DETAIL_KEY && detail.value == Self::RESTART_VALUE)
    }
}
