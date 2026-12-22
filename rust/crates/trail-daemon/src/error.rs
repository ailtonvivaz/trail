//! Errors on the wire: a `TrailError` in the `{ok:false,error}` envelope, with the HTTP status
//! the Swift daemon uses for each code and a fresh correlation id.

use axum::http::{HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use trail_api::{ErrorCode, ErrorEnvelope, ProtocolVersion, TrailError};

pub const PROTOCOL_HEADER: &str = "x-trail-protocol-version";

/// `corr-<uuid>`, the correlation id format of every response.
pub fn correlation_id() -> String {
    format!("corr-{}", uuid::Uuid::new_v4())
}

/// HTTP status for each error code (the same table as the Swift `DaemonWireMapper`).
pub fn http_status(code: ErrorCode) -> StatusCode {
    use ErrorCode as C;
    match code {
        C::InvalidArgument => StatusCode::BAD_REQUEST,
        C::Unauthenticated => StatusCode::UNAUTHORIZED,
        C::Forbidden => StatusCode::FORBIDDEN,
        C::DeviceNotFound | C::ApplicationNotInstalled | C::TargetNotFound | C::ScrollContainerNotFound => {
            StatusCode::NOT_FOUND
        }
        C::InputUnsupported | C::UnsupportedCaptureFormat => StatusCode::UNPROCESSABLE_ENTITY,
        C::ProtocolMismatch => StatusCode::UPGRADE_REQUIRED,
        C::Internal => StatusCode::INTERNAL_SERVER_ERROR,
        C::ActionOutcomeUnknown => StatusCode::BAD_GATEWAY,
        C::DaemonUnavailable
        | C::HostTransportUnavailable
        | C::DeviceNotReady
        | C::CapabilityUnavailable
        | C::RunnerBuildFailed
        | C::RunnerInstallFailed
        | C::RunnerUnavailable
        | C::RunnerIncompatible => StatusCode::SERVICE_UNAVAILABLE,
        C::Timeout => StatusCode::GATEWAY_TIMEOUT,
        C::DeviceAmbiguous
        | C::DeviceChanged
        | C::DeviceIdentityConflict
        | C::ApplicationNotForeground
        | C::ApplicationContextChanged
        | C::ApplicationNotRunning
        | C::ApplicationCrashed
        | C::ApplicationNotResponding
        | C::TargetAmbiguous
        | C::TargetNotActionable
        | C::SystemOverlayPresent
        | C::SimulatorFeatureDisabled
        | C::ScreenReaderStateMismatch
        | C::ClaimConflict
        | C::DeviceControlConflict
        | C::DeviceInUse
        | C::DeviceInUseByThisTrail
        | C::ConfirmationRequired
        | C::LicenseRequired
        | C::SessionStale
        | C::ObservationStale
        | C::Cancelled => StatusCode::CONFLICT,
    }
}

/// An error a handler returns; rendered as the contract's error envelope.
#[derive(Debug)]
pub struct ApiError(pub TrailError);

impl From<TrailError> for ApiError {
    fn from(error: TrailError) -> Self {
        Self(error)
    }
}

impl ApiError {
    pub fn new(code: ErrorCode, message: impl Into<String>) -> Self {
        Self(TrailError::new(code, message))
    }

    /// A route of the contract that this daemon does not serve yet. It says so plainly instead
    /// of pretending to work.
    pub fn not_ported(operation: &str) -> Self {
        Self(
            TrailError::new(ErrorCode::CapabilityUnavailable, "This operation is not available in this Trail daemon yet.")
                .detail("reason", "not_ported")
                .detail("operation", operation),
        )
    }

    pub fn internal(context: &str, error: impl std::fmt::Display) -> Self {
        tracing::warn!(context, %error, "operation failed");
        Self(TrailError::new(ErrorCode::Internal, "The daemon could not complete the operation."))
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        let mut error = self.0;
        if error.correlation_id == "unknown" {
            error.correlation_id = correlation_id();
        }
        let status = http_status(error.code);
        let body = serde_json::to_vec(&ErrorEnvelope::from(error)).unwrap_or_else(|_| {
            br#"{"ok":false,"error":{"code":"internal","message":"The daemon could not encode an error.","retryable":false,"correlationId":"corr-encoding","details":[],"causes":[]}}"#.to_vec()
        });
        let mut response = (status, body).into_response();
        let headers = response.headers_mut();
        headers.insert(axum::http::header::CONTENT_TYPE, HeaderValue::from_static("application/json"));
        if let Ok(value) = HeaderValue::from_str(&ProtocolVersion::CURRENT.to_string()) {
            headers.insert(PROTOCOL_HEADER, value);
        }
        response
    }
}

pub type ApiResult<T> = Result<T, ApiError>;
