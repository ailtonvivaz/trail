//! Trail's one error type: a closed code, an English message, whether trying again can help, and
//! key/value details that say what to do next.

use serde::{Deserialize, Serialize};
use std::borrow::Cow;
use std::fmt;

/// The closed set of failures Trail reports. The raw value is the code on the wire.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum TrailErrorCode {
    InvalidArgument,
    Unauthenticated,
    Forbidden,
    ProtocolMismatch,
    DaemonUnavailable,
    HostTransportUnavailable,
    DeviceNotFound,
    DeviceAmbiguous,
    DeviceNotReady,
    DeviceChanged,
    DeviceIdentityConflict,
    CapabilityUnavailable,
    ApplicationNotForeground,
    ApplicationContextChanged,
    ApplicationNotRunning,
    ApplicationNotInstalled,
    /// The target application's process died during the action or wait, or is dead from a crash
    /// it had before it. Details carry the crash id and summary (`trail crash show <id>`).
    ApplicationCrashed,
    /// The target application is not responding while its process lives: Android declared an
    /// ANR during the action or wait. Details carry the ANR's crash id and summary.
    ApplicationNotResponding,
    TargetNotFound,
    TargetAmbiguous,
    TargetNotActionable,
    /// A scroll (J3) found nothing that scrolls: no `within` match, no scrollable ancestor of the
    /// target, no scrollable on screen. Trail never swipes blind.
    ScrollContainerNotFound,
    InputUnsupported,
    ActionOutcomeUnknown,
    /// A `fill` ran, and reading the field back found neither the requested text nor a masked
    /// form of it. Details carry `expected` and `observed`. Not retryable: the fill already
    /// changed the field, so the caller reads the screen before acting again.
    /// A system surface (permission dialog, SpringBoard alert, framework dialog) covers the
    /// application and the element target is not in it. Its elements are in the snapshot like any
    /// other; the agent acts on one of them. Detail `systemOwner` names who draws it (Android's
    /// dialog may add none). Trail never acts on it by itself.
    SystemOverlayPresent,
    RunnerBuildFailed,
    RunnerInstallFailed,
    RunnerUnavailable,
    RunnerIncompatible,
    /// A Capture package written in a format newer than this Trail reads.
    UnsupportedCaptureFormat,
    /// An action needs a guest feature this Simulator's profile has turned off. The action did
    /// not run: Trail never turns a service back on by itself.
    SimulatorFeatureDisabled,
    /// The action declared `expectScreenReader` and the device's reader is in the other state.
    /// Nothing ran; details carry `expected`, `actual` and `reader`. Trail never turns the reader
    /// on or off by itself (D9).
    ScreenReaderStateMismatch,
    ClaimConflict,
    /// Another agent (CLI or MCP client) currently holds exclusive control of this device.
    /// Details name the holder; control frees after inactivity or when released.
    DeviceControlConflict,
    /// Another Trail on this Mac (another build, worktree or data folder) holds the device. Its
    /// details name the holder; the device is taken over only when the user asks.
    DeviceInUse,
    /// The operation needs a device this daemon is using: a Session is open on it. The caller
    /// stops that use first (`trail devices forget` of a physical device, for example).
    DeviceInUseByThisTrail,
    /// A mutating or irreversible operation needs the person's confirmation before it runs (the
    /// daemon asks a human). Details carry `effect`, `scope` and `summary`. Nothing ran.
    ConfirmationRequired,
    /// A setup needs licenses accepted before it runs. Detail `licenses` lists the ids,
    /// comma-separated. Nothing ran.
    LicenseRequired,
    SessionStale,
    ObservationStale,
    Cancelled,
    Timeout,
    Internal,
}

impl TrailErrorCode {
    /// Every code, in declaration order.
    pub const ALL: &'static [TrailErrorCode] = &[
        TrailErrorCode::InvalidArgument,
        TrailErrorCode::Unauthenticated,
        TrailErrorCode::Forbidden,
        TrailErrorCode::ProtocolMismatch,
        TrailErrorCode::DaemonUnavailable,
        TrailErrorCode::HostTransportUnavailable,
        TrailErrorCode::DeviceNotFound,
        TrailErrorCode::DeviceAmbiguous,
        TrailErrorCode::DeviceNotReady,
        TrailErrorCode::DeviceChanged,
        TrailErrorCode::DeviceIdentityConflict,
        TrailErrorCode::CapabilityUnavailable,
        TrailErrorCode::ApplicationNotForeground,
        TrailErrorCode::ApplicationContextChanged,
        TrailErrorCode::ApplicationNotRunning,
        TrailErrorCode::ApplicationNotInstalled,
        TrailErrorCode::ApplicationCrashed,
        TrailErrorCode::ApplicationNotResponding,
        TrailErrorCode::TargetNotFound,
        TrailErrorCode::TargetAmbiguous,
        TrailErrorCode::TargetNotActionable,
        TrailErrorCode::ScrollContainerNotFound,
        TrailErrorCode::InputUnsupported,
        TrailErrorCode::ActionOutcomeUnknown,
        TrailErrorCode::SystemOverlayPresent,
        TrailErrorCode::RunnerBuildFailed,
        TrailErrorCode::RunnerInstallFailed,
        TrailErrorCode::RunnerUnavailable,
        TrailErrorCode::RunnerIncompatible,
        TrailErrorCode::UnsupportedCaptureFormat,
        TrailErrorCode::SimulatorFeatureDisabled,
        TrailErrorCode::ScreenReaderStateMismatch,
        TrailErrorCode::ClaimConflict,
        TrailErrorCode::DeviceControlConflict,
        TrailErrorCode::DeviceInUse,
        TrailErrorCode::DeviceInUseByThisTrail,
        TrailErrorCode::ConfirmationRequired,
        TrailErrorCode::LicenseRequired,
        TrailErrorCode::SessionStale,
        TrailErrorCode::ObservationStale,
        TrailErrorCode::Cancelled,
        TrailErrorCode::Timeout,
        TrailErrorCode::Internal,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            TrailErrorCode::InvalidArgument => "invalid_argument",
            TrailErrorCode::Unauthenticated => "unauthenticated",
            TrailErrorCode::Forbidden => "forbidden",
            TrailErrorCode::ProtocolMismatch => "protocol_mismatch",
            TrailErrorCode::DaemonUnavailable => "daemon_unavailable",
            TrailErrorCode::HostTransportUnavailable => "host_transport_unavailable",
            TrailErrorCode::DeviceNotFound => "device_not_found",
            TrailErrorCode::DeviceAmbiguous => "device_ambiguous",
            TrailErrorCode::DeviceNotReady => "device_not_ready",
            TrailErrorCode::DeviceChanged => "device_changed",
            TrailErrorCode::DeviceIdentityConflict => "device_identity_conflict",
            TrailErrorCode::CapabilityUnavailable => "capability_unavailable",
            TrailErrorCode::ApplicationNotForeground => "application_not_foreground",
            TrailErrorCode::ApplicationContextChanged => "application_context_changed",
            TrailErrorCode::ApplicationNotRunning => "application_not_running",
            TrailErrorCode::ApplicationNotInstalled => "application_not_installed",
            TrailErrorCode::ApplicationCrashed => "application_crashed",
            TrailErrorCode::ApplicationNotResponding => "application_not_responding",
            TrailErrorCode::TargetNotFound => "target_not_found",
            TrailErrorCode::TargetAmbiguous => "target_ambiguous",
            TrailErrorCode::TargetNotActionable => "target_not_actionable",
            TrailErrorCode::ScrollContainerNotFound => "scroll_container_not_found",
            TrailErrorCode::InputUnsupported => "input_unsupported",
            TrailErrorCode::ActionOutcomeUnknown => "action_outcome_unknown",
            TrailErrorCode::SystemOverlayPresent => "system_overlay_present",
            TrailErrorCode::RunnerBuildFailed => "runner_build_failed",
            TrailErrorCode::RunnerInstallFailed => "runner_install_failed",
            TrailErrorCode::RunnerUnavailable => "runner_unavailable",
            TrailErrorCode::RunnerIncompatible => "runner_incompatible",
            TrailErrorCode::UnsupportedCaptureFormat => "unsupported_capture_format",
            TrailErrorCode::SimulatorFeatureDisabled => "simulator_feature_disabled",
            TrailErrorCode::ScreenReaderStateMismatch => "screen_reader_state_mismatch",
            TrailErrorCode::ClaimConflict => "claim_conflict",
            TrailErrorCode::DeviceControlConflict => "device_control_conflict",
            TrailErrorCode::DeviceInUse => "device_in_use",
            TrailErrorCode::DeviceInUseByThisTrail => "device_in_use_by_this_trail",
            TrailErrorCode::ConfirmationRequired => "confirmation_required",
            TrailErrorCode::LicenseRequired => "license_required",
            TrailErrorCode::SessionStale => "session_stale",
            TrailErrorCode::ObservationStale => "observation_stale",
            TrailErrorCode::Cancelled => "cancelled",
            TrailErrorCode::Timeout => "timeout",
            TrailErrorCode::Internal => "internal",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.iter().copied().find(|code| code.as_str() == raw)
    }
}

impl fmt::Display for TrailErrorCode {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl Serialize for TrailErrorCode {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(self.as_str())
    }
}

impl<'de> Deserialize<'de> for TrailErrorCode {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let raw = Cow::<'de, str>::deserialize(deserializer)?;
        Self::from_raw(&raw).ok_or_else(|| serde::de::Error::custom("unknown Trail error code"))
    }
}

/// One fact about a failure. Keys are a closed vocabulary the wire filters.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TrailErrorDetail {
    pub key: String,
    pub value: String,
}

impl TrailErrorDetail {
    pub fn new(key: impl Into<String>, value: impl Into<String>) -> Self {
        Self { key: key.into(), value: value.into() }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TrailError {
    pub code: TrailErrorCode,
    pub message: String,
    pub retryable: bool,
    pub details: Vec<TrailErrorDetail>,
    pub causes: Vec<TrailErrorCode>,
}

pub type TrailResult<T> = Result<T, TrailError>;

impl TrailError {
    /// A failure that trying again does not cure, with no details.
    pub fn new(code: TrailErrorCode, message: impl Into<String>) -> Self {
        Self { code, message: message.into(), retryable: false, details: Vec::new(), causes: Vec::new() }
    }

    #[must_use]
    pub fn retryable(mut self, retryable: bool) -> Self {
        self.retryable = retryable;
        self
    }

    /// Adds a detail; details keep the order they are added in.
    #[must_use]
    pub fn detail(mut self, key: impl Into<String>, value: impl Into<String>) -> Self {
        self.details.push(TrailErrorDetail::new(key, value));
        self
    }

    #[must_use]
    pub fn cause(mut self, code: TrailErrorCode) -> Self {
        self.causes.push(code);
        self
    }

    /// The value of the first detail with this key.
    pub fn detail_value(&self, key: &str) -> Option<&str> {
        self.details.iter().find(|detail| detail.key == key).map(|detail| detail.value.as_str())
    }
}

impl fmt::Display for TrailError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.code, self.message)
    }
}

impl std::error::Error for TrailError {}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_code_round_trips_through_its_raw_value() {
        for code in TrailErrorCode::ALL {
            assert_eq!(TrailErrorCode::from_raw(code.as_str()), Some(*code));
            let json = serde_json::to_string(code).unwrap();
            assert_eq!(serde_json::from_str::<TrailErrorCode>(&json).unwrap(), *code);
        }
        assert_eq!(TrailErrorCode::from_raw("nonsense"), None);
    }

    #[test]
    fn describes_itself_by_code_and_message() {
        let error = TrailError::new(TrailErrorCode::Timeout, "The operation exceeded its deadline.")
            .retryable(true)
            .detail("operation", "ping");
        assert_eq!(error.to_string(), "timeout: The operation exceeded its deadline.");
        assert_eq!(error.detail_value("operation"), Some("ping"));
        assert_eq!(error.detail_value("missing"), None);
    }
}
