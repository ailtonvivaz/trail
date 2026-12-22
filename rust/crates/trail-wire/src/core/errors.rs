//! Errors as they leave the daemon.

use trail_api as api;
use trail_base::{TrailError, TrailErrorCode};

use crate::core::mapping::same_variants;

/// An error ready to answer a request with.
#[derive(Debug, Clone, PartialEq)]
pub struct DaemonWireError {
    pub status_code: u16,
    pub envelope: api::ErrorEnvelope,
}

/// The detail keys a client may see. This is a privacy boundary: a key that is not here never
/// leaves the daemon.
const SAFE_ERROR_DETAIL_KEYS: &[&str] = &[
    "actionId",
    // An action batch refused or busy: which step (counted from 1) and tool, and the batch.
    "batchId",
    "step",
    "tool",
    // target_not_actionable: where the element is (normalized) and what covers it.
    "coveringElementId",
    "x",
    "y",
    "applicationId",
    "candidateCount",
    "cause",
    // scroll failures (target_not_found, target_not_actionable, scroll_container_not_found,
    // timeout): swipes spent, the direction of the last one and the scrolled container.
    // Counts, an enum word and a snapshot node id, so nothing new leaks.
    "containerId",
    "direction",
    "swipes",
    // runner_build_failed for a stale development Runner APK: which build input changed after
    // the APK was packaged, relative to the Runner's own project (never a user path).
    "changedInput",
    // input_unsupported for text the iOS keyboard cannot type: which character, and where
    // (in characters). One character of the caller's own request, so nothing new leaks.
    "characterOffset",
    "capability",
    "connectionId",
    "cleanupCode",
    // `application_crashed`: which crash, and its summary, so the CLI and an
    // agent can say why the app died and `trail crash show` it without another call.
    "crashId",
    "crashKind",
    "crashCompleteness",
    "crashPendingReason",
    "crashMessage",
    "crashTopFrame",
    "crashOccurredAt",
    "crashOccurredBeforeRequest",
    "processId",
    "cleanupResource",
    "deviceId",
    // A device pairing or Wi‑Fi connection that fails: the stable `SafeDiagnostic` code
    // (`adb_local_network_denied`, `wireless_route_timeout`…) a client turns into guidance.
    "diagnostic",
    "actualStatus",
    "duplicateNamespace",
    "field",
    "elementId",
    "expectedStatus",
    "existingNamespace",
    // Which program hung. Without it a subprocess timeout reaches the CLI, the MCP
    // and the Desktop as "The operation exceeded its deadline." and names nothing — the
    // reader cannot tell xcodebuild from simctl from codesign. Three Runner failures once
    // left a report that could not say what timed out.
    "executable",
    "generation",
    "holderBuild",
    "holderDataHome",
    "holderExecutable",
    "holderOwnerId",
    "holderProcessId",
    "holderSince",
    "namespace",
    "operation",
    "operationId",
    // A refused screen read (B8): the presence the application context observed and how it
    // knew it. State the caller can read itself with `app context`, so nothing new leaks.
    "presence",
    "presenceOrigin",
    // application_not_foreground: the application observed in front (a bundle or package id).
    "foregroundApplicationId",
    "providerId",
    "requiredFlag",
    "existingProviderId",
    "duplicateProviderId",
    "reason",
    "unsupportedCharacter",
    "remediation",
    "requested",
    "requiredMacOSMajorVersion",
    "requiredXcodeMajorVersion",
    "macOSVersion",
    "xcodeVersion",
    // confirmation_required: the effect asked about, its scope and the English summary of
    // what would happen. Fixed words from the daemon, never device data.
    "effect",
    "scope",
    "summary",
    // Platform setup refusals (confirmation_required, insufficient disk): the plan and the
    // space numbers, so CLI/MCP can say what would download and how much room it needs.
    "steps",
    "downloadBytes",
    "peakDiskBytes",
    "needBytes",
    "freeBytes",
    // license_required: the license ids the plan needs accepted, comma-separated.
    "licenses",
    "state",
    "sessionId",
    "setting",
    "settingHelper",
    "sourceId",
    "sourceKind",
    "snapshotId",
    // system_overlay_present: who draws the surface over the app (a bundle or package id).
    "systemOwner",
    // screen_reader_state_mismatch: what the action expected, what the device has, which reader.
    "expected",
    "actual",
    "reader",
    "stableId",
    "supported",
    "table",
    "value",
    "rawValue",
];

same_variants!(pub fn error_code(TrailErrorCode) -> api::ErrorCode {
    InvalidArgument, Unauthenticated, Forbidden, ProtocolMismatch, DaemonUnavailable,
    HostTransportUnavailable, DeviceNotFound, DeviceAmbiguous, DeviceNotReady, DeviceChanged,
    DeviceIdentityConflict, CapabilityUnavailable, ApplicationNotForeground,
    ApplicationContextChanged, ApplicationNotRunning, ApplicationNotInstalled,
    ApplicationCrashed, ApplicationNotResponding, TargetNotFound, TargetAmbiguous,
    TargetNotActionable, ScrollContainerNotFound, InputUnsupported, ActionOutcomeUnknown,
    SystemOverlayPresent, RunnerBuildFailed, RunnerInstallFailed, RunnerUnavailable,
    RunnerIncompatible, UnsupportedCaptureFormat, SimulatorFeatureDisabled,
    ScreenReaderStateMismatch, ClaimConflict, DeviceControlConflict, DeviceInUse,
    DeviceInUseByThisTrail, ConfirmationRequired, LicenseRequired, SessionStale,
    ObservationStale, Cancelled, Timeout, Internal,
});

/// The answer for work that was stopped before it finished.
pub fn cancelled_error() -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "The daemon operation was cancelled.")
}

/// The answer for a failure that is not a Trail error: nothing of it leaves the daemon.
pub fn unexpected_error() -> TrailError {
    TrailError::new(
        TrailErrorCode::Internal,
        "The daemon could not complete the operation.",
    )
    .cause(TrailErrorCode::Internal)
}

pub fn wire_error(error: &TrailError, correlation_id: &str) -> DaemonWireError {
    DaemonWireError {
        status_code: status_code(error.code),
        envelope: api::ErrorEnvelope {
            ok: false,
            error: error_model(error, correlation_id),
        },
    }
}

pub fn error_model(error: &TrailError, correlation_id: &str) -> api::TrailError {
    api::TrailError {
        code: error_code(error.code),
        message: error.message.clone(),
        retryable: error.retryable,
        correlation_id: correlation_id.to_owned(),
        details: safe_error_details(error),
        causes: error.causes.iter().copied().map(error_code).collect(),
    }
}

/// The error's details a client may see: only allowlisted keys leave the daemon.
pub fn safe_error_details(error: &TrailError) -> Vec<api::ErrorDetail> {
    error
        .details
        .iter()
        .filter(|detail| SAFE_ERROR_DETAIL_KEYS.contains(&detail.key.as_str()))
        .map(|detail| api::ErrorDetail {
            key: detail.key.clone(),
            value: detail.value.clone(),
        })
        .collect()
}

/// The body and headers of a failed request.
#[derive(Debug, Clone, PartialEq)]
pub struct ErrorResponse {
    pub status_code: u16,
    /// The value of `X-Trail-Protocol-Version`.
    pub protocol_version: String,
    pub body: api::ErrorEnvelope,
}

pub fn error_response(
    error: &TrailError,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> ErrorResponse {
    let mapped = wire_error(error, correlation_id);
    ErrorResponse {
        status_code: mapped.status_code,
        protocol_version: version.to_string(),
        body: mapped.envelope,
    }
}

/// The HTTP status a code is answered with.
pub fn status_code(code: TrailErrorCode) -> u16 {
    use TrailErrorCode as Code;
    match code {
        Code::InvalidArgument => 400,
        Code::Unauthenticated => 401,
        Code::Forbidden => 403,
        Code::DeviceNotFound
        | Code::ApplicationNotInstalled
        | Code::TargetNotFound
        | Code::ScrollContainerNotFound => 404,
        Code::DeviceAmbiguous
        | Code::DeviceChanged
        | Code::DeviceIdentityConflict
        | Code::ApplicationNotForeground
        | Code::ApplicationContextChanged
        | Code::ApplicationNotRunning
        | Code::ApplicationCrashed
        | Code::ApplicationNotResponding
        | Code::TargetAmbiguous
        | Code::TargetNotActionable
        | Code::SystemOverlayPresent
        | Code::SimulatorFeatureDisabled
        | Code::ScreenReaderStateMismatch
        | Code::ClaimConflict
        | Code::DeviceControlConflict
        | Code::DeviceInUse
        | Code::DeviceInUseByThisTrail
        | Code::ConfirmationRequired
        | Code::LicenseRequired
        | Code::SessionStale
        | Code::ObservationStale
        | Code::Cancelled => 409,
        Code::ProtocolMismatch => 426,
        Code::InputUnsupported | Code::UnsupportedCaptureFormat => 422,
        Code::ActionOutcomeUnknown => 502,
        Code::Timeout => 504,
        Code::DaemonUnavailable
        | Code::HostTransportUnavailable
        | Code::DeviceNotReady
        | Code::CapabilityUnavailable
        | Code::RunnerBuildFailed
        | Code::RunnerInstallFailed
        | Code::RunnerUnavailable
        | Code::RunnerIncompatible => 503,
        Code::Internal => 500,
    }
}
