//! One traffic observation: a request, its response, its timing or its failure.

use std::collections::BTreeMap;

use serde::{Deserialize, Deserializer, Serialize};
use trail_base::{TrailError, TrailErrorCode, TrailResult};

use crate::support::text::{contains_control, is_trimmed};

/// Header names (lowercase once in an event) and their values in arrival order.
pub type NetworkHeaders = BTreeMap<String, Vec<String>>;

macro_rules! closed_enum {
    ($(#[$meta:meta])* $name:ident { $($case:ident => $raw:literal),+ $(,)? }) => {
        $(#[$meta])*
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
        pub enum $name {
            $(#[serde(rename = $raw)] $case),+
        }

        impl $name {
            pub const ALL: &'static [Self] = &[$(Self::$case),+];

            pub const fn as_str(self) -> &'static str {
                match self {
                    $(Self::$case => $raw),+
                }
            }

            pub fn from_raw(raw: &str) -> Option<Self> {
                Self::ALL.iter().copied().find(|value| value.as_str() == raw)
            }
        }
    };
}

closed_enum!(NetworkEventKind { Request => "request", Response => "response", Timing => "timing", Error => "error" });

closed_enum!(NetworkFailureStage {
    Request => "request",
    Response => "response",
    Connect => "connect",
    Tls => "tls",
    Proxy => "proxy",
    Unknown => "unknown",
});

closed_enum!(NetworkFailureKind {
    Dns => "dns",
    Connection => "connection",
    Tls => "tls",
    Timeout => "timeout",
    Cancelled => "cancelled",
    Proxy => "proxy",
    Unknown => "unknown",
});

closed_enum!(NetworkTimingPhaseKind { Upload => "upload", Wait => "wait", Download => "download" });

fn invalid_timing() -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, "Network timing is invalid.")
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize)]
#[non_exhaustive]
pub struct NetworkTimingPhase {
    pub kind: NetworkTimingPhaseKind,
    #[serde(rename = "startMilliseconds")]
    pub start_milliseconds: f64,
    #[serde(rename = "durationMilliseconds")]
    pub duration_milliseconds: f64,
}

impl NetworkTimingPhase {
    pub fn new(kind: NetworkTimingPhaseKind, start_milliseconds: f64, duration_milliseconds: f64) -> TrailResult<Self> {
        if !start_milliseconds.is_finite()
            || start_milliseconds < 0.0
            || !duration_milliseconds.is_finite()
            || duration_milliseconds < 0.0
        {
            return Err(invalid_timing());
        }
        Ok(Self { kind, start_milliseconds, duration_milliseconds })
    }
}

impl<'de> Deserialize<'de> for NetworkTimingPhase {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw {
            kind: NetworkTimingPhaseKind,
            #[serde(rename = "startMilliseconds")]
            start_milliseconds: f64,
            #[serde(rename = "durationMilliseconds")]
            duration_milliseconds: f64,
        }
        let raw = Raw::deserialize(deserializer)?;
        Self::new(raw.kind, raw.start_milliseconds, raw.duration_milliseconds)
            .map_err(|error| serde::de::Error::custom(error.message))
    }
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[non_exhaustive]
pub struct NetworkTiming {
    #[serde(rename = "totalMilliseconds", skip_serializing_if = "Option::is_none")]
    pub total_milliseconds: Option<f64>,
    pub phases: Vec<NetworkTimingPhase>,
}

impl NetworkTiming {
    pub fn new(total_milliseconds: Option<f64>, phases: Vec<NetworkTimingPhase>) -> TrailResult<Self> {
        if !total_milliseconds.is_none_or(|total| total.is_finite() && total >= 0.0) || phases.len() > 8 {
            return Err(invalid_timing());
        }
        Ok(Self { total_milliseconds, phases })
    }
}

impl<'de> Deserialize<'de> for NetworkTiming {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw {
            #[serde(rename = "totalMilliseconds")]
            total_milliseconds: Option<f64>,
            phases: Vec<NetworkTimingPhase>,
        }
        let raw = Raw::deserialize(deserializer)?;
        Self::new(raw.total_milliseconds, raw.phases).map_err(|error| serde::de::Error::custom(error.message))
    }
}

/// Where the retained bytes of one body live: their SHA-256, and what is known about the whole.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize)]
#[non_exhaustive]
pub struct NetworkBodyReference {
    pub sha256: String,
    #[serde(rename = "byteCount")]
    pub byte_count: i64,
    #[serde(rename = "capturedCount")]
    pub captured_count: i64,
    #[serde(rename = "mediaType", skip_serializing_if = "Option::is_none")]
    pub media_type: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub charset: Option<String>,
    #[serde(rename = "contentEncoding", skip_serializing_if = "Option::is_none")]
    pub content_encoding: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub filename: Option<String>,
    pub truncated: bool,
}

impl NetworkBodyReference {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        sha256: impl Into<String>,
        byte_count: i64,
        captured_count: i64,
        media_type: Option<String>,
        charset: Option<String>,
        content_encoding: Option<String>,
        filename: Option<String>,
        truncated: bool,
    ) -> TrailResult<Self> {
        let sha256 = sha256.into();
        let valid = is_sha256(&sha256)
            && byte_count >= 0
            && captured_count >= 0
            && captured_count <= byte_count
            && truncated == (captured_count < byte_count)
            && is_bounded(media_type.as_deref(), 1_024)
            && is_bounded(charset.as_deref(), 256)
            && is_bounded(content_encoding.as_deref(), 256)
            && is_bounded(filename.as_deref(), 4_096);
        if !valid {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Network body reference is invalid."));
        }
        Ok(Self { sha256, byte_count, captured_count, media_type, charset, content_encoding, filename, truncated })
    }
}

impl<'de> Deserialize<'de> for NetworkBodyReference {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw {
            sha256: String,
            #[serde(rename = "byteCount")]
            byte_count: i64,
            #[serde(rename = "capturedCount")]
            captured_count: i64,
            #[serde(rename = "mediaType")]
            media_type: Option<String>,
            charset: Option<String>,
            #[serde(rename = "contentEncoding")]
            content_encoding: Option<String>,
            filename: Option<String>,
            truncated: bool,
        }
        let raw = Raw::deserialize(deserializer)?;
        Self::new(
            raw.sha256,
            raw.byte_count,
            raw.captured_count,
            raw.media_type,
            raw.charset,
            raw.content_encoding,
            raw.filename,
            raw.truncated,
        )
        .map_err(|error| serde::de::Error::custom(error.message))
    }
}

pub(crate) fn is_sha256(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

fn is_bounded(value: Option<&str>, maximum_bytes: usize) -> bool {
    value.is_none_or(|value| !value.is_empty() && value.len() <= maximum_bytes && !contains_control(value))
}

/// What is known about one body without its bytes.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize)]
#[non_exhaustive]
pub struct NetworkBodySummary {
    #[serde(rename = "byteCount")]
    pub byte_count: i64,
    #[serde(rename = "capturedByteCount")]
    pub captured_byte_count: i64,
    pub truncated: bool,
    #[serde(rename = "contentType", skip_serializing_if = "Option::is_none")]
    pub content_type: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reference: Option<NetworkBodyReference>,
}

impl NetworkBodySummary {
    pub fn new(
        byte_count: i64,
        captured_byte_count: i64,
        truncated: bool,
        content_type: Option<String>,
        reference: Option<NetworkBodyReference>,
    ) -> TrailResult<Self> {
        let valid = byte_count >= 0
            && captured_byte_count >= 0
            && captured_byte_count <= byte_count
            && truncated == (captured_byte_count < byte_count)
            && is_bounded(content_type.as_deref(), 1_024)
            && reference.as_ref().is_none_or(|reference| {
                reference.byte_count == byte_count
                    && reference.captured_count == captured_byte_count
                    && reference.truncated == truncated
            });
        if !valid {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Network body summary is invalid."));
        }
        Ok(Self { byte_count, captured_byte_count, truncated, content_type, reference })
    }
}

impl<'de> Deserialize<'de> for NetworkBodySummary {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw {
            #[serde(rename = "byteCount")]
            byte_count: i64,
            #[serde(rename = "capturedByteCount")]
            captured_byte_count: i64,
            truncated: bool,
            #[serde(rename = "contentType")]
            content_type: Option<String>,
            reference: Option<NetworkBodyReference>,
        }
        let raw = Raw::deserialize(deserializer)?;
        Self::new(raw.byte_count, raw.captured_byte_count, raw.truncated, raw.content_type, raw.reference)
            .map_err(|error| serde::de::Error::custom(error.message))
    }
}

/// One immutable traffic observation. Payload groups are optional on the wire but construction
/// enforces exactly the group selected by `kind`.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[non_exhaustive]
pub struct NetworkEvent {
    pub kind: NetworkEventKind,
    #[serde(rename = "flowId")]
    pub flow_id: String,
    #[serde(rename = "observedAt")]
    pub observed_at: String,
    #[serde(rename = "monotonicNanoseconds", skip_serializing_if = "Option::is_none")]
    pub monotonic_nanoseconds: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub method: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub status: Option<i64>,
    #[serde(rename = "statusText", skip_serializing_if = "Option::is_none")]
    pub status_text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub headers: Option<NetworkHeaders>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub body: Option<NetworkBodySummary>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub timing: Option<NetworkTiming>,
    #[serde(rename = "failureStage", skip_serializing_if = "Option::is_none")]
    pub failure_stage: Option<NetworkFailureStage>,
    #[serde(rename = "failureKind", skip_serializing_if = "Option::is_none")]
    pub failure_kind: Option<NetworkFailureKind>,
    #[serde(rename = "errorCode", skip_serializing_if = "Option::is_none")]
    pub error_code: Option<String>,
    #[serde(rename = "errorMessage", skip_serializing_if = "Option::is_none")]
    pub error_message: Option<String>,
}

#[derive(Default, Deserialize)]
struct RawEvent {
    kind: Option<NetworkEventKind>,
    #[serde(rename = "flowId")]
    flow_id: Option<String>,
    #[serde(rename = "observedAt")]
    observed_at: Option<String>,
    #[serde(rename = "monotonicNanoseconds")]
    monotonic_nanoseconds: Option<u64>,
    method: Option<String>,
    url: Option<String>,
    status: Option<i64>,
    #[serde(rename = "statusText")]
    status_text: Option<String>,
    headers: Option<NetworkHeaders>,
    body: Option<NetworkBodySummary>,
    timing: Option<NetworkTiming>,
    #[serde(rename = "failureStage")]
    failure_stage: Option<NetworkFailureStage>,
    #[serde(rename = "failureKind")]
    failure_kind: Option<NetworkFailureKind>,
    #[serde(rename = "errorCode")]
    error_code: Option<String>,
    #[serde(rename = "errorMessage")]
    error_message: Option<String>,
}

impl NetworkEvent {
    pub fn request(
        flow_id: impl Into<String>,
        observed_at: impl Into<String>,
        monotonic_nanoseconds: Option<u64>,
        method: impl Into<String>,
        url: impl Into<String>,
        headers: NetworkHeaders,
        body: Option<NetworkBodySummary>,
    ) -> TrailResult<Self> {
        Self::validated(RawEvent {
            kind: Some(NetworkEventKind::Request),
            flow_id: Some(flow_id.into()),
            observed_at: Some(observed_at.into()),
            monotonic_nanoseconds,
            method: Some(method.into()),
            url: Some(url.into()),
            headers: Some(headers),
            body,
            ..RawEvent::default()
        })
    }

    pub fn response(
        flow_id: impl Into<String>,
        observed_at: impl Into<String>,
        monotonic_nanoseconds: Option<u64>,
        status: i64,
        status_text: Option<String>,
        headers: NetworkHeaders,
        body: Option<NetworkBodySummary>,
    ) -> TrailResult<Self> {
        Self::validated(RawEvent {
            kind: Some(NetworkEventKind::Response),
            flow_id: Some(flow_id.into()),
            observed_at: Some(observed_at.into()),
            monotonic_nanoseconds,
            status: Some(status),
            status_text,
            headers: Some(headers),
            body,
            ..RawEvent::default()
        })
    }

    pub fn timing(
        flow_id: impl Into<String>,
        observed_at: impl Into<String>,
        monotonic_nanoseconds: Option<u64>,
        timing: NetworkTiming,
    ) -> TrailResult<Self> {
        Self::validated(RawEvent {
            kind: Some(NetworkEventKind::Timing),
            flow_id: Some(flow_id.into()),
            observed_at: Some(observed_at.into()),
            monotonic_nanoseconds,
            timing: Some(timing),
            ..RawEvent::default()
        })
    }

    #[allow(clippy::too_many_arguments)]
    pub fn failure(
        flow_id: impl Into<String>,
        observed_at: impl Into<String>,
        monotonic_nanoseconds: Option<u64>,
        stage: NetworkFailureStage,
        failure_kind: Option<NetworkFailureKind>,
        code: Option<String>,
        message: impl Into<String>,
    ) -> TrailResult<Self> {
        Self::validated(RawEvent {
            kind: Some(NetworkEventKind::Error),
            flow_id: Some(flow_id.into()),
            observed_at: Some(observed_at.into()),
            monotonic_nanoseconds,
            failure_stage: Some(stage),
            failure_kind,
            error_code: code,
            error_message: Some(message.into()),
            ..RawEvent::default()
        })
    }

    fn validated(raw: RawEvent) -> TrailResult<Self> {
        let identity_error = || TrailError::new(TrailErrorCode::InvalidArgument, "Network event identity is invalid.");
        let kind = raw.kind.ok_or_else(identity_error)?;
        let flow_id = raw.flow_id.ok_or_else(identity_error)?;
        let observed_at = raw.observed_at.ok_or_else(identity_error)?;
        if !is_token(&flow_id, 255) || !is_token(&observed_at, 128) || !valid_headers(raw.headers.as_ref()) {
            return Err(identity_error());
        }
        let token =
            |value: &Option<String>, maximum: usize| value.as_deref().is_some_and(|value| is_token(value, maximum));
        let shape_is_valid = match kind {
            NetworkEventKind::Request => {
                token(&raw.method, 64)
                    && token(&raw.url, 16 * 1_024)
                    && raw.headers.is_some()
                    && raw.status.is_none()
                    && raw.status_text.is_none()
                    && raw.timing.is_none()
                    && raw.failure_stage.is_none()
                    && raw.failure_kind.is_none()
                    && raw.error_code.is_none()
                    && raw.error_message.is_none()
            }
            NetworkEventKind::Response => {
                raw.status.is_some_and(|status| (100..=999).contains(&status))
                    && raw.headers.is_some()
                    && raw.method.is_none()
                    && raw.url.is_none()
                    && raw.timing.is_none()
                    && raw.failure_stage.is_none()
                    && raw.failure_kind.is_none()
                    && raw.error_code.is_none()
                    && raw.error_message.is_none()
                    && (raw.status_text.is_none() || token(&raw.status_text, 1_024))
            }
            NetworkEventKind::Timing => {
                raw.timing.is_some()
                    && raw.method.is_none()
                    && raw.url.is_none()
                    && raw.status.is_none()
                    && raw.headers.is_none()
                    && raw.body.is_none()
                    && raw.status_text.is_none()
                    && raw.failure_stage.is_none()
                    && raw.failure_kind.is_none()
                    && raw.error_code.is_none()
                    && raw.error_message.is_none()
            }
            NetworkEventKind::Error => {
                raw.failure_stage.is_some()
                    && token(&raw.error_message, 4_096)
                    && raw.method.is_none()
                    && raw.url.is_none()
                    && raw.status.is_none()
                    && raw.headers.is_none()
                    && raw.body.is_none()
                    && raw.timing.is_none()
                    && raw.status_text.is_none()
                    && (raw.error_code.is_none() || token(&raw.error_code, 1_024))
            }
        };
        if !shape_is_valid {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Network event payload is invalid."));
        }
        Ok(Self {
            kind,
            flow_id,
            observed_at,
            monotonic_nanoseconds: raw.monotonic_nanoseconds,
            method: raw.method,
            url: raw.url,
            status: raw.status,
            status_text: raw.status_text,
            headers: raw.headers.map(normalized_headers),
            body: raw.body,
            timing: raw.timing,
            failure_stage: raw.failure_stage,
            failure_kind: raw.failure_kind,
            error_code: raw.error_code,
            error_message: raw.error_message,
        })
    }
}

impl<'de> Deserialize<'de> for NetworkEvent {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        use serde::de::Error;
        let raw = RawEvent::deserialize(deserializer)?;
        if raw.kind.is_none() {
            return Err(D::Error::missing_field("kind"));
        }
        if raw.flow_id.is_none() {
            return Err(D::Error::missing_field("flowId"));
        }
        if raw.observed_at.is_none() {
            return Err(D::Error::missing_field("observedAt"));
        }
        Self::validated(raw).map_err(|error| D::Error::custom(error.message))
    }
}

fn is_token(value: &str, maximum_bytes: usize) -> bool {
    !value.is_empty() && value.len() <= maximum_bytes && is_trimmed(value)
}

fn valid_headers(headers: Option<&NetworkHeaders>) -> bool {
    headers.is_none_or(|headers| {
        headers.len() <= 256
            && headers.iter().all(|(name, values)| {
                is_token(name, 256) && values.len() <= 64 && values.iter().all(|value| value.len() <= 16 * 1_024)
            })
    })
}

fn normalized_headers(headers: NetworkHeaders) -> NetworkHeaders {
    let mut normalized = NetworkHeaders::new();
    for (name, values) in headers {
        normalized.entry(name.to_lowercase()).or_default().extend(values);
    }
    normalized
}

#[cfg(test)]
mod tests {
    use super::*;

    fn headers(pairs: &[(&str, &[&str])]) -> NetworkHeaders {
        pairs
            .iter()
            .map(|(name, values)| ((*name).to_owned(), values.iter().map(|v| (*v).to_owned()).collect()))
            .collect()
    }

    #[test]
    fn construction_enforces_the_payload_group_of_the_kind() {
        let request = NetworkEvent::request(
            "flow",
            "2026-08-02T12:00:00Z",
            Some(1),
            "GET",
            "https://example.test/",
            headers(&[("Accept", &["a"]), ("accept", &["b"])]),
            None,
        )
        .unwrap();
        assert_eq!(request.headers.as_ref().unwrap()["accept"].len(), 2);
        assert!(NetworkEvent::request("flow", "now", None, "GET", " https://x", NetworkHeaders::new(), None).is_err());
        assert!(NetworkEvent::response("flow", "now", None, 99, None, NetworkHeaders::new(), None).is_err());
        let failure = NetworkEvent::failure("", "now", None, NetworkFailureStage::Tls, None, None, "x").unwrap_err();
        assert_eq!(failure.message, "Network event identity is invalid.");
        let payload = NetworkEvent::failure("flow", "now", None, NetworkFailureStage::Tls, None, None, "").unwrap_err();
        assert_eq!(payload.message, "Network event payload is invalid.");
    }

    #[test]
    fn decoding_validates_like_construction_and_round_trips() {
        let event = NetworkEvent::response(
            "flow",
            "2026-08-02T12:00:00Z",
            Some(7),
            201,
            Some("Created".into()),
            headers(&[("set-cookie", &["a=1", "b=2"])]),
            Some(NetworkBodySummary::new(3, 3, false, Some("text/plain".into()), None).unwrap()),
        )
        .unwrap();
        let encoded = serde_json::to_string(&event).unwrap();
        assert_eq!(serde_json::from_str::<NetworkEvent>(&encoded).unwrap(), event);
        assert!(serde_json::from_str::<NetworkEvent>(r#"{"kind":"timing","flowId":"f","observedAt":"t"}"#).is_err());
        assert!(serde_json::from_str::<NetworkEvent>(r#"{"broken":true}"#).is_err());
    }

    #[test]
    fn body_metadata_and_references_must_agree() {
        let sha = "a".repeat(64);
        assert!(NetworkBodyReference::new(sha.clone(), 4, 4, None, None, None, None, false).is_ok());
        assert!(NetworkBodyReference::new(sha.clone(), 4, 3, None, None, None, None, false).is_err());
        assert!(NetworkBodyReference::new("A".repeat(64), 4, 4, None, None, None, None, false).is_err());
        let reference = NetworkBodyReference::new(sha, 8, 4, None, None, None, None, true).unwrap();
        assert!(NetworkBodySummary::new(8, 4, true, None, Some(reference.clone())).is_ok());
        assert!(NetworkBodySummary::new(9, 4, true, None, Some(reference)).is_err());
        assert!(NetworkTiming::new(Some(f64::NAN), Vec::new()).is_err());
        assert!(NetworkTimingPhase::new(NetworkTimingPhaseKind::Wait, -1.0, 1.0).is_err());
    }
}
