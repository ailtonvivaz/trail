//! The one translation of a physical-device service failure into a `TrailError`.
//!
//! Only a lost tunnel retires the Session: `TunnelLost` (or a generation that is no longer alive)
//! becomes `device_not_ready` / `device_disconnected` with no marker. Every other failure belongs to
//! the one call: it is marked generation-intact so the Session goes on. A timeout on a change stays
//! `action_outcome_unknown` and not retryable (the caller must not repeat an action blindly), but it
//! does not bring the Session down.

use std::any::Any;

use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailErrorDetail};
use trail_device::{DeviceDisconnection, PhysicalDeviceDiagnostic};
use trail_runtime::SessionComponentFailure;

use crate::{
    IosDeviceFailureContext, IosDeviceFailureMapper, IosDeviceInputFailure, IosDeviceMediaFailure,
    IosDeviceMirrorError, IosDeviceServiceFailure, IosDeviceSlowLinkTracker, PhysicalDeviceMirroring,
};

/// What a device call does to the device, which decides what a timeout means.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum IosDeviceCallKind {
    /// A read: a timeout only means no answer.
    Read,
    /// Changes the device: a timeout leaves the outcome unknown.
    Change,
    /// An install: a change whose device refusals are also mapped to the install diagnostics.
    Install,
}

/// What the media call was doing, which decides the reason of a failure that left the tunnel alive.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum IosDeviceMediaCall {
    Status,
    Open,
    Screenshot,
}

pub struct IosDeviceFailureContainment;

impl IosDeviceFailureContainment {
    /// `reason` of a service link that failed while the tunnel was alive.
    pub const SERVICE_LINK_LOST_REASON: &'static str = "service_link_lost";
    /// `reason` of a refusal or an unexpected failure the device reported.
    pub const DEVICE_REFUSED_REASON: &'static str = "device_refused";
    /// `reason` of a call not sent because the device service did not answer recently (backoff
    /// window).
    pub const SERVICE_BACKOFF_REASON: &'static str = "device_service_backoff";

    /// - `generation_alive`: `false` when the generation is known dead at translation time; it wins
    ///   over the failure.
    /// - `context`: how the device's own text is mapped to a diagnostic.
    /// - `unsupported_reason`: what a missing service means for the caller.
    /// - `details`: public details added to every error (device, capability, operation).
    /// - `slow_link`: counts the timeouts that left the tunnel alive.
    #[allow(clippy::too_many_arguments)]
    pub fn trail_error(
        failure: &IosDeviceServiceFailure,
        kind: IosDeviceCallKind,
        device_id: &DeviceId,
        generation_alive: bool,
        context: IosDeviceFailureContext,
        unsupported_reason: PhysicalDeviceDiagnostic,
        details: &[TrailErrorDetail],
        slow_link: Option<&IosDeviceSlowLinkTracker>,
    ) -> TrailError {
        let mut all = vec![TrailErrorDetail::new("deviceId", device_id.as_str())];
        all.extend_from_slice(details);
        if matches!(failure, IosDeviceServiceFailure::TunnelLost(_)) || !generation_alive {
            return disconnected(all);
        }
        let context = if kind == IosDeviceCallKind::Install { IosDeviceFailureContext::Install } else { context };
        if let Some(diagnostic) = IosDeviceFailureMapper::diagnostic(failure, context) {
            all.push(TrailErrorDetail::new("reason", diagnostic.code));
            all.extend(diagnostic.fields.into_iter().map(|field| TrailErrorDetail::new(field.key, field.value)));
            return with_details(TrailError::new(TrailErrorCode::InvalidArgument, diagnostic.message), all)
                .generation_intact();
        }
        let reason = |all: &mut Vec<TrailErrorDetail>, reason: &str| {
            all.push(TrailErrorDetail::new("reason", reason));
        };
        let (error, details) = match failure {
            IosDeviceServiceFailure::TunnelLost(_) => return disconnected(all),
            IosDeviceServiceFailure::Unavailable(_) => {
                reason(&mut all, Self::SERVICE_LINK_LOST_REASON);
                let error = TrailError::new(
                    TrailErrorCode::CapabilityUnavailable,
                    "The physical device's service link failed; the device itself is still connected.",
                )
                .retryable(true);
                (error, all)
            }
            IosDeviceServiceFailure::Timeout(_) => {
                if let Some(slow_link) = slow_link {
                    slow_link.record_timeout();
                }
                let read = kind == IosDeviceCallKind::Read;
                let code = if read { TrailErrorCode::Timeout } else { TrailErrorCode::ActionOutcomeUnknown };
                let error = TrailError::new(code, "The physical device did not answer in time.").retryable(read);
                (error, all)
            }
            // Nothing was sent: a change did not happen (not `action_outcome_unknown`), and the
            // slow-link counter is not fed (no device traffic, no new evidence).
            IosDeviceServiceFailure::BackingOff(message) => {
                reason(&mut all, Self::SERVICE_BACKOFF_REASON);
                (TrailError::new(TrailErrorCode::CapabilityUnavailable, message).retryable(true), all)
            }
            IosDeviceServiceFailure::Unsupported(message) => {
                reason(&mut all, unsupported_reason.as_str());
                (TrailError::new(TrailErrorCode::CapabilityUnavailable, message), all)
            }
            IosDeviceServiceFailure::Rejected(message) => {
                (TrailError::new(TrailErrorCode::InvalidArgument, message), all)
            }
            IosDeviceServiceFailure::Refused(message) | IosDeviceServiceFailure::Other(message) => {
                reason(&mut all, Self::DEVICE_REFUSED_REASON);
                (TrailError::new(TrailErrorCode::CapabilityUnavailable, message), all)
            }
        };
        with_details(error, details).generation_intact()
    }

    /// Any error of a device call as a `TrailError`: a `TrailError` keeps its meaning, a service
    /// failure is translated, the rest is told as an unexpected device failure named by its type.
    #[allow(clippy::too_many_arguments)]
    pub fn map<E: std::error::Error + 'static>(
        error: &E,
        kind: IosDeviceCallKind,
        device_id: &DeviceId,
        generation_alive: bool,
        context: IosDeviceFailureContext,
        unsupported_reason: PhysicalDeviceDiagnostic,
        details: &[TrailErrorDetail],
        slow_link: Option<&IosDeviceSlowLinkTracker>,
    ) -> TrailError {
        let any: &dyn Any = error;
        if let Some(error) = any.downcast_ref::<TrailError>() {
            return error.clone();
        }
        let other;
        let failure = match any.downcast_ref::<IosDeviceServiceFailure>() {
            Some(failure) => failure,
            None => {
                let name = std::any::type_name::<E>();
                let name = name.rsplit("::").next().unwrap_or(name);
                other = IosDeviceServiceFailure::Other(name.to_owned());
                &other
            }
        };
        Self::trail_error(failure, kind, device_id, generation_alive, context, unsupported_reason, details, slow_link)
    }

    /// A failed HID or orientation send as a `TrailError`. `delivered` counts the phases of this
    /// action already acknowledged: with any, the action is half done and its outcome unknown
    /// whatever the cause.
    ///
    /// - `TunnelLost` (or a dead generation): `device_disconnected` with no marker, so the Session is
    ///   retired; an action with delivered phases keeps `action_outcome_unknown` (non-retryable)
    ///   gaining the disconnected reason.
    /// - `Unavailable` (service link dropped, tunnel alive): `capability_unavailable` /
    ///   `service_link_lost`, retryable, generation intact; with delivered phases
    ///   `action_outcome_unknown`, generation intact.
    /// - `Timeout`: `action_outcome_unknown`, non-retryable, generation intact.
    /// - `Rejected`, `Other`: nothing delivered is an `internal` retryable refusal; with delivered
    ///   phases the same `action_outcome_unknown`. Both generation intact.
    pub fn input_error(
        failure: &IosDeviceInputFailure,
        delivered: usize,
        device_id: &DeviceId,
        generation_alive: bool,
        context: &[TrailErrorDetail],
        slow_link: Option<&IosDeviceSlowLinkTracker>,
    ) -> TrailError {
        let unknown = with_details(
            TrailError::new(
                TrailErrorCode::ActionOutcomeUnknown,
                "The touch may have reached the device, but its acknowledgement was not received. Read the screen before repeating the action.",
            ),
            context.to_vec(),
        );
        if matches!(failure, IosDeviceInputFailure::TunnelLost(_)) || !generation_alive {
            return if delivered > 0 {
                unknown.disconnecting(device_id)
            } else {
                TrailError::device_disconnected(device_id)
            };
        }
        match failure {
            IosDeviceInputFailure::TunnelLost(_) => TrailError::device_disconnected(device_id),
            IosDeviceInputFailure::Timeout(_) => {
                if let Some(slow_link) = slow_link {
                    slow_link.record_timeout();
                }
                unknown.generation_intact()
            }
            _ if delivered > 0 => unknown.generation_intact(),
            IosDeviceInputFailure::Unavailable(_) => {
                let mut details = vec![TrailErrorDetail::new("deviceId", device_id.as_str())];
                details.extend_from_slice(context);
                details.push(TrailErrorDetail::new("reason", Self::SERVICE_LINK_LOST_REASON));
                with_details(
                    TrailError::new(
                        TrailErrorCode::CapabilityUnavailable,
                        "The physical device's input link failed; the device itself is still connected. Retry.",
                    )
                    .retryable(true),
                    details,
                )
                .generation_intact()
            }
            IosDeviceInputFailure::Rejected(_) | IosDeviceInputFailure::Other(_) => with_details(
                TrailError::new(TrailErrorCode::Internal, "The physical device refused the touch before it was sent.")
                    .retryable(true),
                context.to_vec(),
            )
            .generation_intact(),
        }
    }

    /// A failed media call as a `TrailError`. Only `TunnelLost` (or a dead generation) is
    /// `device_not_ready` / `device_disconnected`, which retires the Session; everything else is a
    /// retryable `capability_unavailable` marked generation intact with a stable reason:
    ///
    /// | call | failure | reason |
    /// |---|---|---|
    /// | any | `TunnelLost` | `device_disconnected` (`device_not_ready`, retires) |
    /// | status | `Unavailable` | `service_link_lost` |
    /// | status | other | `media_status_unavailable` |
    /// | open | `Unavailable` | `service_link_lost` |
    /// | open | `Refused` | `media_stream_refused` |
    /// | open | other | `media_stream_open_failed` |
    /// | screenshot | any | `screenshot_failed` |
    pub fn media_error(
        failure: &IosDeviceMediaFailure,
        call: IosDeviceMediaCall,
        device_id: &DeviceId,
        generation_alive: bool,
        slow_link: Option<&IosDeviceSlowLinkTracker>,
    ) -> TrailError {
        if matches!(failure, IosDeviceMediaFailure::TunnelLost(_)) || !generation_alive {
            return disconnected(vec![TrailErrorDetail::new("deviceId", device_id.as_str())]);
        }
        if matches!(failure, IosDeviceMediaFailure::Timeout(_))
            && let Some(slow_link) = slow_link
        {
            slow_link.record_timeout();
        }
        let major = PhysicalDeviceMirroring::LAST_CORE_MEDIA_IO_MAJOR_VERSION;
        let (reason, message) = match (call, failure) {
            (_, IosDeviceMediaFailure::UsbReconfiguration(message)) => {
                return IosDeviceMirrorError::not_ready(device_id, message, "cmio_usb_reconfiguration");
            }
            (_, IosDeviceMediaFailure::CameraPermissionRequired(_)) => {
                return camera(
                    device_id,
                    "camera_permission_required",
                    format!("Camera access is needed to mirror a device with iOS {major} or earlier via USB."),
                );
            }
            (_, IosDeviceMediaFailure::CameraPermissionDenied(_)) => {
                return camera(
                    device_id,
                    "camera_permission_denied",
                    format!(
                        "Camera access is denied. Allow Camera access for Trail in System Settings to mirror this device (iOS {major} or earlier) via USB."
                    ),
                );
            }
            (IosDeviceMediaCall::Screenshot, _) => {
                ("screenshot_failed", "The physical device screenshot failed. Retry.")
            }
            (_, IosDeviceMediaFailure::Unavailable(_)) => (
                Self::SERVICE_LINK_LOST_REASON,
                "The physical device's media service link failed; the device itself is still connected. Retry.",
            ),
            (IosDeviceMediaCall::Status, _) => (
                "media_status_unavailable",
                "The physical device's media server could not be read. Retry; if it keeps failing, reconnect the device.",
            ),
            (IosDeviceMediaCall::Open, IosDeviceMediaFailure::Refused(_)) => {
                ("media_stream_refused", "The physical device refused to start the screen stream.")
            }
            (IosDeviceMediaCall::Open, _) => (
                "media_stream_open_failed",
                "The screen stream of the physical device could not be started. Retry; if it keeps failing, reconnect the device.",
            ),
        };
        TrailError::new(TrailErrorCode::CapabilityUnavailable, message)
            .retryable(true)
            .detail("deviceId", device_id.as_str())
            .detail("reason", reason)
            .generation_intact()
    }
}

fn with_details(mut error: TrailError, details: Vec<TrailErrorDetail>) -> TrailError {
    error.details = details;
    error
}

fn camera(device_id: &DeviceId, reason: &str, message: String) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, message)
        .detail("deviceId", device_id.as_str())
        .detail("reason", reason)
        .generation_intact()
}

/// The tunnel is gone: no marker, so the Session is retired.
fn disconnected(mut details: Vec<TrailErrorDetail>) -> TrailError {
    details.push(TrailErrorDetail::new("reason", PhysicalDeviceDiagnostic::DeviceDisconnected.as_str()));
    with_details(
        TrailError::new(TrailErrorCode::DeviceNotReady, "The connection to the physical device was lost.")
            .retryable(true),
        details,
    )
}
