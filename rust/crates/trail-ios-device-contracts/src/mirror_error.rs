//! The errors of the mirror's media path, with a stable `reason`. Only a lost connection is
//! `device_not_ready` (the Runtime retires the Session for it); a busy, refused or failed mirror is
//! a retryable `capability_unavailable` that leaves the Session alive.

use trail_base::{DeviceId, TrailError, TrailErrorCode};
use trail_device::PhysicalDeviceDiagnostic;
use trail_runtime::SessionComponentFailure;

use crate::{IosDeviceFailureContainment, IosDeviceMediaCall, IosDeviceMediaFailure};

pub struct IosDeviceMirrorError;

fn error(code: TrailErrorCode, device_id: &DeviceId, message: &str, retryable: bool, reason: &str) -> TrailError {
    TrailError::new(code, message).retryable(retryable).detail("deviceId", device_id.as_str()).detail("reason", reason)
}

impl IosDeviceMirrorError {
    /// The mirror cannot start now but the device and its Session are fine: retry later.
    pub fn refused(device_id: &DeviceId, message: &str, reason: &str) -> TrailError {
        error(TrailErrorCode::CapabilityUnavailable, device_id, message, true, reason).generation_intact()
    }

    pub fn not_ready(device_id: &DeviceId, message: &str, reason: &str) -> TrailError {
        error(TrailErrorCode::DeviceNotReady, device_id, message, true, reason)
    }

    /// A capability the device does not give, with a stable `reason`.
    pub fn unavailable(device_id: &DeviceId, message: &str, reason: &str) -> TrailError {
        error(TrailErrorCode::CapabilityUnavailable, device_id, message, false, reason)
    }

    /// Another client (Device Hub, Xcode, another mirror app or Trail) started its own stream after
    /// ours and the device moved the video there: this mirror pauses and does not reopen on its own,
    /// or the two would take the screen from each other in a loop. Opening it again takes the screen
    /// back.
    pub fn taken(device_id: &DeviceId) -> TrailError {
        Self::unavailable(
            device_id,
            "Another app is showing this device's screen. Open the mirror again to take it back.",
            PhysicalDeviceDiagnostic::MediaSessionTaken.as_str(),
        )
    }

    /// The connection to the device was lost: the tunnel closed or the display service is gone.
    pub fn disconnected(device_id: &DeviceId, message: &str) -> TrailError {
        Self::not_ready(device_id, message, PhysicalDeviceDiagnostic::DeviceDisconnected.as_str())
    }

    pub fn status(failure: &IosDeviceMediaFailure, device_id: &DeviceId) -> TrailError {
        IosDeviceFailureContainment::media_error(failure, IosDeviceMediaCall::Status, device_id, true, None)
    }

    pub fn open(failure: &IosDeviceMediaFailure, device_id: &DeviceId) -> TrailError {
        IosDeviceFailureContainment::media_error(failure, IosDeviceMediaCall::Open, device_id, true, None)
    }
}
