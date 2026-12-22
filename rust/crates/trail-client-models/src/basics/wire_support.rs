//! What every mapping from the generated wire types shares.

use super::{
    ResponseMetadata, SafeDiagnostic, TrailClientError, TrailClientErrorCode, TrailErrorDetail,
    TrailProtocolVersion, trimmed,
};

/// The protocol's error for output that breaks its own contract.
pub(crate) fn invalid_output(field: &str) -> TrailClientError {
    TrailClientError::new(
        TrailClientErrorCode::ProtocolMismatch,
        "The daemon returned invalid output data.",
    )
    .with_details(vec![TrailErrorDetail::new("field", field)])
}

pub(crate) fn invalid_wire_integer(field: &str) -> TrailClientError {
    TrailClientError::new(
        TrailClientErrorCode::Internal,
        "The daemon returned an invalid numeric value.",
    )
    .with_details(vec![TrailErrorDetail::new("field", field)])
}

pub(crate) fn is_canonical_identifier(value: &str) -> bool {
    !value.is_empty() && trimmed(value) == value
}

pub(crate) fn wire_protocol_version(source: trail_api::ProtocolVersion) -> TrailProtocolVersion {
    TrailProtocolVersion {
        major: source.major,
        minor: source.minor,
    }
}

pub(crate) fn wire_metadata(source: trail_api::ResponseMetadata) -> ResponseMetadata {
    ResponseMetadata {
        protocol_version: wire_protocol_version(source.protocol_version),
        correlation_id: source.correlation_id,
    }
}

pub(crate) fn error_detail(source: trail_api::ErrorDetail) -> TrailErrorDetail {
    TrailErrorDetail {
        key: source.key,
        value: source.value,
    }
}

pub fn error_code(source: trail_api::ErrorCode) -> TrailClientErrorCode {
    TrailClientErrorCode::from_raw(source.as_str()).unwrap_or(TrailClientErrorCode::Internal)
}

pub fn client_error(source: trail_api::TrailError) -> TrailClientError {
    TrailClientError {
        code: error_code(source.code),
        message: source.message,
        retryable: source.retryable,
        correlation_id: source.correlation_id,
        details: source.details.into_iter().map(error_detail).collect(),
        causes: source.causes.into_iter().map(error_code).collect(),
    }
}

pub(crate) fn safe_diagnostic(source: trail_api::SafeDiagnostic) -> SafeDiagnostic {
    SafeDiagnostic {
        code: source.code,
        message: source.message,
        fields: source
            .fields
            .unwrap_or_default()
            .into_iter()
            .map(error_detail)
            .collect(),
    }
}

/// The generated enum whose wire value is `raw`.
pub(crate) fn wire_value<T: serde::de::DeserializeOwned>(raw: &str) -> Option<T> {
    serde_json::from_value(serde_json::Value::String(raw.to_owned())).ok()
}

/// A count or length as a wire integer; values past `i64::MAX` saturate.
pub(crate) fn wire_integer(value: u64) -> i64 {
    i64::try_from(value).unwrap_or(i64::MAX)
}
