//! The diagnostics the Camera tool reports.

use trail_device::{DiagnosticField, SafeDiagnostic};
use trail_tools::{CameraSourceKind, ToolCapabilityId};

use crate::camera_host_catalog::CameraHostAuthorization;
use crate::camera_runtime_error::IosCameraRuntimeError;
use crate::{IOS_SIMULATOR_TOOLS_PROVIDER_ID, hooks_unavailable_diagnostic};

pub(crate) const PRODUCER_FAILED_CODE: &str = "ios_camera_producer_failed";

fn field(key: &str, value: impl Into<String>) -> DiagnosticField {
    DiagnosticField::new(key, value.into())
}

pub(crate) fn camera_unavailable_diagnostic(operation: Option<&str>) -> SafeDiagnostic {
    hooks_unavailable_diagnostic(ToolCapabilityId::Camera, operation, Vec::new())
}

fn authorization_code(authorization: CameraHostAuthorization) -> &'static str {
    match authorization {
        CameraHostAuthorization::Authorized => "ios_camera_host_device_unavailable",
        CameraHostAuthorization::Denied => "ios_camera_host_authorization_denied",
        CameraHostAuthorization::Restricted => "ios_camera_host_authorization_restricted",
        CameraHostAuthorization::NotDetermined => "ios_camera_host_authorization_not_determined",
    }
}

/// Why the webcam source cannot run now.
pub(crate) fn webcam_diagnostic(authorization: CameraHostAuthorization) -> SafeDiagnostic {
    let message = match authorization {
        CameraHostAuthorization::Authorized => "No host camera is currently available.",
        CameraHostAuthorization::NotDetermined => "Host Camera access has not been requested yet.",
        CameraHostAuthorization::Denied => "Host Camera access was denied.",
        CameraHostAuthorization::Restricted => "Host Camera access is restricted.",
    };
    SafeDiagnostic::new(
        authorization_code(authorization),
        message,
        vec![
            field("providerId", IOS_SIMULATOR_TOOLS_PROVIDER_ID),
            field("capability", ToolCapabilityId::Camera.as_str()),
            field("source", CameraSourceKind::Webcam.as_str()),
        ],
    )
}

pub(crate) fn diagnostic(error: &IosCameraRuntimeError, code: &str) -> SafeDiagnostic {
    if let IosCameraRuntimeError::HostCameraUnauthorized(authorization) = error {
        return SafeDiagnostic::new(
            authorization_code(*authorization),
            error.to_string(),
            vec![
                field("providerId", IOS_SIMULATOR_TOOLS_PROVIDER_ID),
                field("source", CameraSourceKind::Webcam.as_str()),
                field("authorization", authorization.as_str()),
            ],
        );
    }
    SafeDiagnostic::new(code, error.to_string(), vec![field("errorType", error.type_name())])
}

pub(crate) fn rollback_diagnostic(error: &IosCameraRuntimeError) -> Option<SafeDiagnostic> {
    let IosCameraRuntimeError::RollbackFailed { rollback, .. } = error else { return None };
    Some(SafeDiagnostic::new("ios_camera_runtime_rollback_failed", rollback.as_str(), Vec::new()))
}

pub(crate) fn producer_failed_diagnostic(message: &str) -> SafeDiagnostic {
    SafeDiagnostic::new(PRODUCER_FAILED_CODE, message, Vec::new())
}

/// The runtime's own message, or the relaunch hint of a configured hook no app has loaded.
pub(crate) fn runtime_diagnostic(
    message: Option<&str>,
    awaits_relaunch: bool,
    application_id: Option<&str>,
) -> Option<SafeDiagnostic> {
    if let Some(message) = message {
        return Some(SafeDiagnostic::new("ios_camera_runtime", message, Vec::new()));
    }
    awaits_relaunch.then(|| {
        SafeDiagnostic::new(
            "ios_camera_app_relaunch_required",
            "Relaunch the target app to activate the Camera hook.",
            application_id.map(|id| field("applicationId", id)).into_iter().collect(),
        )
    })
}
