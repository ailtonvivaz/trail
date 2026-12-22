//! Queries over the flows a Network traffic holds.

use serde::{Deserialize, Serialize};
use trail_api as api;

use super::network_event_models::{
    NetworkBodySummary, NetworkEventKind, NetworkFailureKind, NetworkFailureStage, NetworkTiming,
    NetworkTimingPhase, NetworkTimingPhaseKind,
};
use crate::{ResponseMetadata, TrailClientError, TrailClientErrorCode, TrailErrorDetail};
use crate::{invalid_output, wire_metadata};

crate::wire_enum! {
    NetworkFlowQueryOperation {
        List => "list",
        Detail => "detail",
        Schema => "schema",
    }
}

/// Narrows a flow list on the daemon before the recency `limit` keeps the newest matches, so
/// telemetry cannot push the wanted call out of the window. All given criteria must match. Only
/// meaningful for `list`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct NetworkFlowQueryFilter {
    /// Case-insensitive substring of the URL host.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub host: Option<String>,
    /// Case-insensitive exact HTTP method.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub method: Option<String>,
    /// An exact status code (`404`) or a class (`4xx`); a flow with no response never matches.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub status: Option<String>,
    /// Case-sensitive substring of the URL path.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub route: Option<String>,
}

impl NetworkFlowQueryFilter {
    pub fn is_empty(&self) -> bool {
        *self == Self::default()
    }

    /// Rejects what the daemon would reject, before the round trip.
    pub fn validate(&self) -> Result<(), TrailClientError> {
        let invalid = |field: &str, message: String| {
            TrailClientError::new(TrailClientErrorCode::InvalidArgument, message)
                .with_details(vec![TrailErrorDetail::new("field", field)])
        };
        for (field, value) in [
            ("host", &self.host),
            ("method", &self.method),
            ("route", &self.route),
        ] {
            if value.as_deref() == Some("") {
                return Err(invalid(
                    field,
                    format!("The Network {field} filter must not be empty."),
                ));
            }
        }
        if let Some(status) = &self.status {
            let lowered = status.to_lowercase();
            let is_class = lowered.chars().count() == 3
                && lowered.ends_with("xx")
                && lowered
                    .chars()
                    .next()
                    .and_then(|first| first.to_digit(10))
                    .is_some_and(|digit| (1..=5).contains(&digit));
            let is_code = status.len() == 3
                && status
                    .parse::<i64>()
                    .is_ok_and(|code| (100..=599).contains(&code));
            if !is_class && !is_code {
                return Err(invalid(
                    "status",
                    "The Network status filter must be a code such as 404 or a class such as 4xx."
                        .to_owned(),
                ));
            }
        }
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NetworkFlowSummary {
    #[serde(rename = "flowId")]
    pub flow_id: String,
    pub observed_at: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub method: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub status: Option<i64>,
    pub event_kinds: Vec<NetworkEventKind>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NetworkFlowEventDetail {
    pub kind: NetworkEventKind,
    pub observed_at: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub monotonic_nanoseconds: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub method: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub status: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub status_text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub body: Option<NetworkBodySummary>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub timing: Option<NetworkTiming>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub failure_stage: Option<NetworkFailureStage>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub failure_kind: Option<NetworkFailureKind>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error_code: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error_message: Option<String>,
}

crate::wire_enum! {
    NetworkBodyDirection {
        Request => "request",
        Response => "response",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NetworkBodySchemaSummary {
    pub direction: NetworkBodyDirection,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub content_type: Option<String>,
    pub schema_available: bool,
    pub reason: String,
}

impl NetworkBodySchemaSummary {
    /// Bodies are not kept for schema inference, so none is available.
    pub fn new(direction: NetworkBodyDirection, content_type: Option<String>) -> Self {
        Self {
            direction,
            content_type,
            schema_available: false,
            reason: "body_not_retained".to_owned(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NetworkFlowQueryResult {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "trafficId")]
    pub traffic_id: String,
    pub operation: NetworkFlowQueryOperation,
    pub active: bool,
    pub dropped_event_count: i64,
    pub flows: Vec<NetworkFlowSummary>,
    pub events: Vec<NetworkFlowEventDetail>,
    pub schemas: Vec<NetworkBodySchemaSummary>,
    pub metadata: ResponseMetadata,
}

// --- Wire ---

impl From<NetworkFlowQueryOperation> for api::NetworkFlowQueryOperation {
    fn from(source: NetworkFlowQueryOperation) -> Self {
        match source {
            NetworkFlowQueryOperation::List => Self::List,
            NetworkFlowQueryOperation::Detail => Self::Detail,
            NetworkFlowQueryOperation::Schema => Self::Schema,
        }
    }
}

fn flow_summary(source: api::NetworkFlowSummary) -> Result<NetworkFlowSummary, TrailClientError> {
    let event_kinds = source
        .event_kinds
        .iter()
        .map(|kind| {
            NetworkEventKind::from_raw(kind.as_str())
                .ok_or_else(|| invalid_output("networkFlowQuery.eventKind"))
        })
        .collect::<Result<_, _>>()?;
    Ok(NetworkFlowSummary {
        flow_id: source.flow_id,
        observed_at: source.observed_at,
        method: source.method,
        url: source.url,
        status: source.status,
        event_kinds,
    })
}

fn timing(source: api::NetworkTiming) -> Result<NetworkTiming, TrailClientError> {
    let phases = source
        .phases
        .into_iter()
        .map(|phase| {
            let kind = NetworkTimingPhaseKind::from_raw(phase.kind.as_str())
                .ok_or_else(|| invalid_output("networkFlowQuery.timing.kind"))?;
            NetworkTimingPhase::new(kind, phase.start_milliseconds, phase.duration_milliseconds)
        })
        .collect::<Result<_, TrailClientError>>()?;
    NetworkTiming::new(source.total_milliseconds, phases)
}

fn flow_event(
    source: api::NetworkFlowEventDetail,
) -> Result<NetworkFlowEventDetail, TrailClientError> {
    let kind = NetworkEventKind::from_raw(source.kind.as_str())
        .ok_or_else(|| invalid_output("networkFlowQuery.event.kind"))?;
    let monotonic_nanoseconds = source
        .monotonic_nanoseconds
        .map(|value| u64::try_from(value).map_err(|_| invalid_output("actionReceipt.duration")))
        .transpose()?;
    Ok(NetworkFlowEventDetail {
        kind,
        observed_at: source.observed_at,
        monotonic_nanoseconds,
        method: source.method,
        url: source.url,
        status: source.status,
        status_text: source.status_text,
        body: source
            .body
            .map(|body| {
                NetworkBodySummary::new(
                    body.byte_count,
                    body.captured_byte_count,
                    body.truncated,
                    body.content_type,
                    None,
                )
            })
            .transpose()?,
        timing: source.timing.map(timing).transpose()?,
        failure_stage: source
            .failure_stage
            .and_then(|stage| NetworkFailureStage::from_raw(stage.as_str())),
        failure_kind: source
            .failure_kind
            .and_then(|kind| NetworkFailureKind::from_raw(kind.as_str())),
        error_code: source.error_code,
        error_message: source.error_message,
    })
}

fn schema_summary(
    source: api::NetworkBodySchemaSummary,
) -> Result<NetworkBodySchemaSummary, TrailClientError> {
    let direction = NetworkBodyDirection::from_raw(source.direction.as_str());
    match direction {
        Some(direction)
            if !source.schema_available && source.reason.as_str() == "body_not_retained" =>
        {
            Ok(NetworkBodySchemaSummary::new(
                direction,
                source.content_type,
            ))
        }
        _ => Err(invalid_output("networkFlowQuery.schema")),
    }
}

impl TryFrom<api::NetworkFlowQueryResponse> for NetworkFlowQueryResult {
    type Error = TrailClientError;

    fn try_from(source: api::NetworkFlowQueryResponse) -> Result<Self, TrailClientError> {
        let operation = NetworkFlowQueryOperation::from_raw(source.operation.as_str());
        let Some(operation) = operation.filter(|_| {
            source.dropped_event_count >= 0
                && source.flows.len() <= 100
                && source.events.len() <= 4
                && source.schemas.len() <= 2
        }) else {
            return Err(invalid_output("networkFlowQuery"));
        };
        let flows = source
            .flows
            .into_iter()
            .map(flow_summary)
            .collect::<Result<_, _>>()?;
        let events = source
            .events
            .into_iter()
            .map(flow_event)
            .collect::<Result<_, _>>()?;
        let schemas = source
            .schemas
            .into_iter()
            .map(schema_summary)
            .collect::<Result<_, _>>()?;
        Ok(Self {
            device_id: source.device_id,
            traffic_id: source.traffic_id,
            operation,
            active: source.active,
            dropped_event_count: source.dropped_event_count,
            flows,
            events,
            schemas,
            metadata: wire_metadata(source.metadata),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn filter_validation_rejects_a_malformed_status_and_empty_criteria() {
        let status = |value: &str| NetworkFlowQueryFilter {
            status: Some(value.into()),
            ..Default::default()
        };
        assert!(status("404").validate().is_ok());
        assert!(status("4XX").validate().is_ok());
        assert!(status("6xx").validate().is_err());
        assert!(status("40").validate().is_err());
        let empty_host = NetworkFlowQueryFilter {
            host: Some(String::new()),
            ..Default::default()
        };
        assert_eq!(
            empty_host.validate().unwrap_err().detail("field"),
            Some("host")
        );
        assert!(NetworkFlowQueryFilter::default().is_empty());
    }

    #[test]
    fn a_flow_query_is_read_from_the_wire() {
        let wire: api::NetworkFlowQueryResponse = serde_json::from_value(json!({
            "deviceId": "ios-simulator:flow-device", "trafficId": "traffic-flow",
            "operation": "detail", "active": false, "droppedEventCount": 0,
            "flows": [{"flowId": "flow-1", "observedAt": "2026-08-03T12:00:00Z", "method": "GET",
                       "url": "https://example.test/flow", "status": 200,
                       "eventKinds": ["request", "response"]}],
            "events": [], "schemas": [],
            "metadata": {"protocolVersion": {"major": 0, "minor": 5}, "correlationId": "corr-flow"}
        }))
        .unwrap();
        let result = NetworkFlowQueryResult::try_from(wire.clone()).unwrap();
        assert_eq!(result.operation, NetworkFlowQueryOperation::Detail);
        assert_eq!(
            result.flows[0].event_kinds,
            [NetworkEventKind::Request, NetworkEventKind::Response]
        );

        let mut negative = wire;
        negative.dropped_event_count = -1;
        let error = NetworkFlowQueryResult::try_from(negative).unwrap_err();
        assert_eq!(error.detail("field"), Some("networkFlowQuery"));
    }
}
