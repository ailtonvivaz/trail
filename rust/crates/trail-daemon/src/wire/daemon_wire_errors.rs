//! How a domain error leaves the daemon: its HTTP status, the details a client may see and the
//! contract's error model.

use trail_api as api;
use trail_base::{TrailError, TrailErrorCode};

/// Only these detail keys leave the daemon; any other detail stays in its logs.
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
    // Scroll failures: swipes spent, the direction of the last one and the scrolled container.
    "containerId",
    "direction",
    "swipes",
    // runner_build_failed for a stale development Runner APK: which build input changed.
    "changedInput",
    // input_unsupported for text the keyboard cannot type: which character, and where.
    "characterOffset",
    "capability",
    "connectionId",
    "cleanupCode",
    // application_crashed: which crash, and its summary.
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
    // A device pairing or Wi-Fi connection that fails: the stable diagnostic code.
    "diagnostic",
    "actualStatus",
    "duplicateNamespace",
    "field",
    "elementId",
    "expectedStatus",
    "existingNamespace",
    // Which program hung, so a subprocess timeout names it.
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
    // A refused screen read: the presence the application context observed and how it knew it.
    "presence",
    "presenceOrigin",
    // application_not_foreground: the application observed in front.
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
    // confirmation_required: the effect asked about, its scope and the English summary.
    "effect",
    "scope",
    "summary",
    // Platform setup refusals: the plan and the space numbers.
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
    // system_overlay_present: who draws the surface over the app.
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

/// The status and envelope of a failed request.
#[derive(Debug, Clone, PartialEq)]
pub struct DaemonWireError {
    pub status_code: u16,
    pub envelope: api::ErrorEnvelope,
}

/// The HTTP status a code is answered with.
pub fn status_code(code: TrailErrorCode) -> u16 {
    use TrailErrorCode as Code;
    match code {
        Code::InvalidArgument => 400,
        Code::Unauthenticated => 401,
        Code::Forbidden => 403,
        Code::DeviceNotFound | Code::ApplicationNotInstalled | Code::TargetNotFound | Code::ScrollContainerNotFound => {
            404
        }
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

/// The contract's code for a domain code; both lists come from the same contract.
pub fn error_code(code: TrailErrorCode) -> api::ErrorCode {
    serde_json::from_value(serde_json::Value::String(code.as_str().to_owned())).unwrap_or(api::ErrorCode::Internal)
}

/// The error's details a client may see: only allowlisted keys leave the daemon.
pub fn safe_error_details(error: &TrailError) -> Vec<api::ErrorDetail> {
    error
        .details
        .iter()
        .filter(|detail| SAFE_ERROR_DETAIL_KEYS.contains(&detail.key.as_str()))
        .map(|detail| api::ErrorDetail { key: detail.key.clone(), value: detail.value.clone() })
        .collect()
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

pub fn wire_error(error: &TrailError, correlation_id: &str) -> DaemonWireError {
    DaemonWireError {
        status_code: status_code(error.code),
        envelope: api::ErrorEnvelope { ok: false, error: error_model(error, correlation_id) },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_code_has_its_status() {
        let expected: &[(TrailErrorCode, u16)] = &[
            (TrailErrorCode::InvalidArgument, 400),
            (TrailErrorCode::Unauthenticated, 401),
            (TrailErrorCode::Forbidden, 403),
            (TrailErrorCode::DeviceNotFound, 404),
            (TrailErrorCode::DeviceInUse, 409),
            (TrailErrorCode::Cancelled, 409),
            (TrailErrorCode::ProtocolMismatch, 426),
            (TrailErrorCode::InputUnsupported, 422),
            (TrailErrorCode::ActionOutcomeUnknown, 502),
            (TrailErrorCode::Timeout, 504),
            (TrailErrorCode::CapabilityUnavailable, 503),
            (TrailErrorCode::Internal, 500),
        ];
        for (code, status) in expected {
            assert_eq!(status_code(*code), *status, "{code}");
        }
        for code in TrailErrorCode::ALL {
            assert_eq!(error_code(*code).as_str(), code.as_str());
        }
    }

    #[test]
    fn only_allowlisted_details_leave_the_daemon() {
        let error = TrailError::new(TrailErrorCode::DeviceInUse, "busy")
            .detail("deviceId", "ios-simulator:00008150-001A2B3C4D5E6F70")
            .detail("path", "/Users/dev/secret")
            .detail("reason", "holder_unresponsive");
        let model = error_model(&error, "corr-1");
        let keys: Vec<&str> = model.details.iter().map(|detail| detail.key.as_str()).collect();
        assert_eq!(keys, vec!["deviceId", "reason"]);
        assert_eq!(model.correlation_id, "corr-1");
    }
}
