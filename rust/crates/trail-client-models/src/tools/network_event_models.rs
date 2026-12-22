//! Live Network events: one immutable, bounded traffic observation each, and the stream that
//! carries them.

use std::collections::BTreeMap;

use serde::{Deserialize, Deserializer, Serialize, de::Error as _};

use super::network_rich_models::NetworkBodyReference;
use crate::{TrailClientError, TrailClientErrorCode, TrailErrorDetail, trimmed};

crate::wire_enum! {
    NetworkEventKind {
        Request => "request",
        Response => "response",
        Timing => "timing",
        Error => "error",
    }
}

crate::wire_enum! {
    NetworkFailureStage {
        Request => "request",
        Response => "response",
        Connect => "connect",
        Tls => "tls",
        Proxy => "proxy",
        Unknown => "unknown",
    }
}

crate::wire_enum! {
    NetworkFailureKind {
        Dns => "dns",
        Connection => "connection",
        Tls => "tls",
        Timeout => "timeout",
        Cancelled => "cancelled",
        Proxy => "proxy",
        Unknown => "unknown",
    }
}

crate::wire_enum! {
    NetworkTimingPhaseKind {
        Upload => "upload",
        Wait => "wait",
        Download => "download",
    }
}

fn invalid_event(field: &str) -> TrailClientError {
    TrailClientError::new(
        TrailClientErrorCode::ProtocolMismatch,
        "The daemon sent an invalid Network event.",
    )
    .with_details(vec![TrailErrorDetail::new("field", field)])
}

fn is_duration(value: f64) -> bool {
    value.is_finite() && value >= 0.0
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
#[non_exhaustive]
pub struct NetworkTimingPhase {
    pub kind: NetworkTimingPhaseKind,
    #[serde(serialize_with = "crate::numbers")]
    pub start_milliseconds: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub duration_milliseconds: f64,
}

impl NetworkTimingPhase {
    pub fn new(
        kind: NetworkTimingPhaseKind,
        start_milliseconds: f64,
        duration_milliseconds: f64,
    ) -> Result<Self, TrailClientError> {
        if !is_duration(start_milliseconds) || !is_duration(duration_milliseconds) {
            return Err(invalid_event("timingPhase"));
        }
        Ok(Self {
            kind,
            start_milliseconds,
            duration_milliseconds,
        })
    }
}

impl<'de> Deserialize<'de> for NetworkTimingPhase {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Raw {
            kind: NetworkTimingPhaseKind,
            start_milliseconds: f64,
            duration_milliseconds: f64,
        }
        let raw = Raw::deserialize(deserializer)?;
        Self::new(raw.kind, raw.start_milliseconds, raw.duration_milliseconds)
            .map_err(D::Error::custom)
    }
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
#[non_exhaustive]
pub struct NetworkTiming {
    #[serde(
        skip_serializing_if = "Option::is_none",
        serialize_with = "crate::numbers"
    )]
    pub total_milliseconds: Option<f64>,
    pub phases: Vec<NetworkTimingPhase>,
}

impl NetworkTiming {
    pub fn new(
        total_milliseconds: Option<f64>,
        phases: Vec<NetworkTimingPhase>,
    ) -> Result<Self, TrailClientError> {
        if !total_milliseconds.is_none_or(is_duration) || phases.len() > 8 {
            return Err(invalid_event("timing"));
        }
        Ok(Self {
            total_milliseconds,
            phases,
        })
    }
}

impl<'de> Deserialize<'de> for NetworkTiming {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Raw {
            total_milliseconds: Option<f64>,
            phases: Vec<NetworkTimingPhase>,
        }
        let raw = Raw::deserialize(deserializer)?;
        Self::new(raw.total_milliseconds, raw.phases).map_err(D::Error::custom)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "camelCase")]
#[non_exhaustive]
pub struct NetworkBodySummary {
    pub byte_count: i64,
    pub captured_byte_count: i64,
    pub truncated: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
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
    ) -> Result<Self, TrailClientError> {
        let reference_matches = reference.as_ref().is_none_or(|reference| {
            reference.byte_count == byte_count
                && reference.captured_count == captured_byte_count
                && reference.truncated == truncated
        });
        if byte_count < 0
            || captured_byte_count < 0
            || captured_byte_count > byte_count
            || truncated != (captured_byte_count < byte_count)
            || content_type
                .as_ref()
                .is_some_and(|value| value.len() > 1_024)
            || !reference_matches
        {
            return Err(invalid_event("body"));
        }
        Ok(Self {
            byte_count,
            captured_byte_count,
            truncated,
            content_type,
            reference,
        })
    }
}

impl<'de> Deserialize<'de> for NetworkBodySummary {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Raw {
            byte_count: i64,
            captured_byte_count: i64,
            truncated: bool,
            content_type: Option<String>,
            reference: Option<NetworkBodyReference>,
        }
        let raw = Raw::deserialize(deserializer)?;
        Self::new(
            raw.byte_count,
            raw.captured_byte_count,
            raw.truncated,
            raw.content_type,
            raw.reference,
        )
        .map_err(D::Error::custom)
    }
}

/// Header values by lowercase name.
pub type NetworkHeaderMap = BTreeMap<String, Vec<String>>;

/// One immutable, bounded traffic observation delivered by Network live events.
///
/// Built only by [`NetworkEvent::request`], [`NetworkEvent::response`], [`NetworkEvent::timing`],
/// [`NetworkEvent::failure`] or by decoding, all of which check the shape of each kind.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(try_from = "NetworkEventParts")]
#[non_exhaustive]
pub struct NetworkEvent {
    pub kind: NetworkEventKind,
    #[serde(rename = "flowId")]
    pub flow_id: String,
    #[serde(rename = "observedAt")]
    pub observed_at: String,
    #[serde(
        rename = "monotonicNanoseconds",
        skip_serializing_if = "Option::is_none"
    )]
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
    pub headers: Option<NetworkHeaderMap>,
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

/// An event before its shape is checked.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct NetworkEventParts {
    kind: NetworkEventKind,
    #[serde(rename = "flowId")]
    flow_id: String,
    observed_at: String,
    monotonic_nanoseconds: Option<u64>,
    method: Option<String>,
    url: Option<String>,
    status: Option<i64>,
    status_text: Option<String>,
    headers: Option<NetworkHeaderMap>,
    body: Option<NetworkBodySummary>,
    timing: Option<NetworkTiming>,
    failure_stage: Option<NetworkFailureStage>,
    failure_kind: Option<NetworkFailureKind>,
    error_code: Option<String>,
    error_message: Option<String>,
}

impl NetworkEventParts {
    fn new(
        kind: NetworkEventKind,
        flow_id: String,
        observed_at: String,
        monotonic_nanoseconds: Option<u64>,
    ) -> Self {
        Self {
            kind,
            flow_id,
            observed_at,
            monotonic_nanoseconds,
            method: None,
            url: None,
            status: None,
            status_text: None,
            headers: None,
            body: None,
            timing: None,
            failure_stage: None,
            failure_kind: None,
            error_code: None,
            error_message: None,
        }
    }
}

fn is_token(value: &str, maximum_bytes: usize) -> bool {
    !value.is_empty() && value.len() <= maximum_bytes && trimmed(value) == value
}

fn valid_headers(headers: Option<&NetworkHeaderMap>) -> bool {
    headers.is_none_or(|headers| {
        headers.len() <= 256
            && headers.iter().all(|(name, values)| {
                is_token(name, 256)
                    && values.len() <= 64
                    && values.iter().all(|value| value.len() <= 16 * 1_024)
            })
    })
}

fn normalized_headers(headers: NetworkHeaderMap) -> NetworkHeaderMap {
    let mut normalized = NetworkHeaderMap::new();
    for (name, values) in headers {
        normalized
            .entry(name.to_lowercase())
            .or_default()
            .extend(values);
    }
    normalized
}

impl TryFrom<NetworkEventParts> for NetworkEvent {
    type Error = TrailClientError;

    fn try_from(parts: NetworkEventParts) -> Result<Self, TrailClientError> {
        if !is_token(&parts.flow_id, 255)
            || !is_token(&parts.observed_at, 128)
            || !valid_headers(parts.headers.as_ref())
        {
            return Err(invalid_event("eventIdentity"));
        }
        let no_failure = parts.failure_stage.is_none()
            && parts.failure_kind.is_none()
            && parts.error_code.is_none()
            && parts.error_message.is_none();
        let no_request = parts.method.is_none() && parts.url.is_none();
        let valid_shape = match parts.kind {
            NetworkEventKind::Request => {
                parts.method.as_deref().is_some_and(|v| is_token(v, 64))
                    && parts
                        .url
                        .as_deref()
                        .is_some_and(|v| is_token(v, 16 * 1_024))
                    && parts.headers.is_some()
                    && parts.status.is_none()
                    && parts.status_text.is_none()
                    && parts.timing.is_none()
                    && no_failure
            }
            NetworkEventKind::Response => {
                parts.status.is_some_and(|v| (100..=999).contains(&v))
                    && parts.headers.is_some()
                    && no_request
                    && parts.timing.is_none()
                    && no_failure
                    && parts
                        .status_text
                        .as_deref()
                        .is_none_or(|v| is_token(v, 1_024))
            }
            NetworkEventKind::Timing => {
                parts.timing.is_some()
                    && no_request
                    && parts.status.is_none()
                    && parts.headers.is_none()
                    && parts.body.is_none()
                    && parts.status_text.is_none()
                    && no_failure
            }
            NetworkEventKind::Error => {
                parts.failure_stage.is_some()
                    && parts
                        .error_message
                        .as_deref()
                        .is_some_and(|v| is_token(v, 4_096))
                    && no_request
                    && parts.status.is_none()
                    && parts.headers.is_none()
                    && parts.body.is_none()
                    && parts.timing.is_none()
                    && parts.status_text.is_none()
                    && parts
                        .error_code
                        .as_deref()
                        .is_none_or(|v| is_token(v, 1_024))
            }
        };
        if !valid_shape {
            return Err(invalid_event("eventPayload"));
        }
        Ok(Self {
            kind: parts.kind,
            flow_id: parts.flow_id,
            observed_at: parts.observed_at,
            monotonic_nanoseconds: parts.monotonic_nanoseconds,
            method: parts.method,
            url: parts.url,
            status: parts.status,
            status_text: parts.status_text,
            headers: parts.headers.map(normalized_headers),
            body: parts.body,
            timing: parts.timing,
            failure_stage: parts.failure_stage,
            failure_kind: parts.failure_kind,
            error_code: parts.error_code,
            error_message: parts.error_message,
        })
    }
}

impl NetworkEvent {
    pub fn request(
        flow_id: impl Into<String>,
        observed_at: impl Into<String>,
        monotonic_nanoseconds: Option<u64>,
        method: impl Into<String>,
        url: impl Into<String>,
        headers: NetworkHeaderMap,
        body: Option<NetworkBodySummary>,
    ) -> Result<Self, TrailClientError> {
        let mut parts = NetworkEventParts::new(
            NetworkEventKind::Request,
            flow_id.into(),
            observed_at.into(),
            monotonic_nanoseconds,
        );
        parts.method = Some(method.into());
        parts.url = Some(url.into());
        parts.headers = Some(headers);
        parts.body = body;
        Self::try_from(parts)
    }

    pub fn response(
        flow_id: impl Into<String>,
        observed_at: impl Into<String>,
        monotonic_nanoseconds: Option<u64>,
        status: i64,
        status_text: Option<String>,
        headers: NetworkHeaderMap,
        body: Option<NetworkBodySummary>,
    ) -> Result<Self, TrailClientError> {
        let mut parts = NetworkEventParts::new(
            NetworkEventKind::Response,
            flow_id.into(),
            observed_at.into(),
            monotonic_nanoseconds,
        );
        parts.status = Some(status);
        parts.status_text = status_text;
        parts.headers = Some(headers);
        parts.body = body;
        Self::try_from(parts)
    }

    pub fn timing(
        flow_id: impl Into<String>,
        observed_at: impl Into<String>,
        monotonic_nanoseconds: Option<u64>,
        timing: NetworkTiming,
    ) -> Result<Self, TrailClientError> {
        let mut parts = NetworkEventParts::new(
            NetworkEventKind::Timing,
            flow_id.into(),
            observed_at.into(),
            monotonic_nanoseconds,
        );
        parts.timing = Some(timing);
        Self::try_from(parts)
    }

    pub fn failure(
        flow_id: impl Into<String>,
        observed_at: impl Into<String>,
        monotonic_nanoseconds: Option<u64>,
        stage: NetworkFailureStage,
        failure_kind: Option<NetworkFailureKind>,
        code: Option<String>,
        message: impl Into<String>,
    ) -> Result<Self, TrailClientError> {
        let mut parts = NetworkEventParts::new(
            NetworkEventKind::Error,
            flow_id.into(),
            observed_at.into(),
            monotonic_nanoseconds,
        );
        parts.failure_stage = Some(stage);
        parts.failure_kind = failure_kind;
        parts.error_code = code;
        parts.error_message = Some(message.into());
        Self::try_from(parts)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NetworkEventStreamOpened {
    #[serde(rename = "streamId")]
    pub stream_id: String,
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    #[serde(rename = "trafficId")]
    pub traffic_id: String,
}

crate::wire_enum! {
    NetworkEventStreamCloseReason {
        ClientRequest => "clientRequest",
        Disconnected => "disconnected",
        Cancelled => "cancelled",
        TrafficStopped => "trafficStopped",
        DaemonShutdown => "daemonShutdown",
        Invalidated => "invalidated",
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum NetworkEventStreamEvent {
    Event {
        sequence: u64,
        network_event: Box<NetworkEvent>,
    },
    Dropped {
        sequence: u64,
        count: u64,
    },
    Closed {
        sequence: u64,
        reason: NetworkEventStreamCloseReason,
    },
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn events_are_decoded_only_with_the_shape_of_their_kind() {
        let json = r#"{"kind":"response","flowId":"flow-1","observedAt":"2026-10-28T12:00:00Z","status":200,"headers":{"A":["1"],"a":["2"]}}"#;
        let event: NetworkEvent = serde_json::from_str(json).unwrap();
        assert_eq!(event.headers.as_ref().unwrap()["a"].len(), 2);
        let written = serde_json::to_string(&event).unwrap();
        assert!(written.starts_with(r#"{"kind":"response","flowId":"flow-1""#));
        assert!(!written.contains("method"));

        let shapeless = json.replace(r#""status":200,"#, "");
        let error = serde_json::from_str::<NetworkEvent>(&shapeless).unwrap_err();
        assert!(error.to_string().contains("invalid Network event"));
    }

    #[test]
    fn timing_bounds_hold_and_integral_numbers_have_no_fraction() {
        let phase = NetworkTimingPhase::new(NetworkTimingPhaseKind::Wait, 1.0, 2.5).unwrap();
        let timing = NetworkTiming::new(Some(3.0), vec![phase]).unwrap();
        assert_eq!(
            serde_json::to_string(&timing).unwrap(),
            r#"{"totalMilliseconds":3,"phases":[{"kind":"wait","startMilliseconds":1,"durationMilliseconds":2.5}]}"#
        );
        assert!(NetworkTiming::new(Some(-1.0), Vec::new()).is_err());
        assert!(NetworkTiming::new(None, vec![phase; 9]).is_err());
        assert!(NetworkBodySummary::new(4, 4, true, None, None).is_err());
    }
}
