//! Flow queries over the retained events of a traffic: redacted summaries, the last events of one
//! flow and what is known about its bodies.

use std::collections::{BTreeSet, HashMap};

use trail_api as api;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_network::{NetworkBodySummary, NetworkEvent, NetworkEventKind};

use crate::core::{exact_int, metadata};
use crate::tools::network::network_timing;

/// The events a traffic still holds.
#[derive(Debug, Clone, Copy)]
pub struct RetainedNetworkEvents<'a> {
    pub events: &'a [NetworkEvent],
    pub dropped_count: i64,
    pub active: bool,
}

/// Whether a flow is listed, judged by all its retained events.
pub type NetworkFlowMatcher<'a> = &'a dyn Fn(&[&NetworkEvent]) -> bool;

/// Which flow or flows to describe. `matches` narrows a list to the flows it accepts, judged by
/// all their retained events.
pub struct NetworkFlowQuery<'a> {
    pub operation: api::NetworkFlowQueryOperation,
    pub flow_id: Option<&'a str>,
    pub limit: usize,
    pub matches: Option<NetworkFlowMatcher<'a>>,
}

pub fn network_flow_query_response(
    device_id: &DeviceId,
    traffic_id: &str,
    query: &NetworkFlowQuery<'_>,
    retained: RetainedNetworkEvents<'_>,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::NetworkFlowQueryResponse> {
    use api::NetworkFlowQueryOperation as Operation;

    let mut grouped: HashMap<&str, Vec<&NetworkEvent>> = HashMap::new();
    let mut last_indexes: HashMap<&str, usize> = HashMap::new();
    for (index, event) in retained.events.iter().enumerate() {
        grouped.entry(&event.flow_id).or_default().push(event);
        last_indexes.insert(&event.flow_id, index);
    }
    let mut ordered: Vec<&str> = grouped.keys().copied().collect();
    ordered.sort_by_key(|id| std::cmp::Reverse(last_indexes[id]));

    let selected: Vec<&str> = match query.operation {
        // Filter the whole ring first: the limit keeps the most recent matches.
        Operation::List => ordered
            .into_iter()
            .filter(|id| query.matches.is_none_or(|matches| matches(&grouped[id])))
            .take(query.limit)
            .collect(),
        Operation::Detail | Operation::Schema => {
            let found = query.flow_id.and_then(|id| grouped.get_key_value(id)).map(|(id, _)| *id);
            let Some(found) = found else {
                return Err(TrailError::new(
                    TrailErrorCode::TargetNotFound,
                    "The retained Network flow was not found.",
                )
                .detail("reason", "not_listed")
                .detail("flowId", query.flow_id.unwrap_or("missing")));
            };
            vec![found]
        }
    };

    let flows = selected.iter().map(|id| flow_summary(id, &grouped[id])).collect();
    let selected_events: &[&NetworkEvent] = query.flow_id.and_then(|id| grouped.get(id)).map_or(&[], Vec::as_slice);
    let events = match query.operation {
        Operation::Detail => selected_events[selected_events.len().saturating_sub(4)..]
            .iter()
            .map(|event| event_detail(event))
            .collect::<TrailResult<_>>()?,
        _ => Vec::new(),
    };
    let schemas = match query.operation {
        Operation::Schema => body_schemas(selected_events),
        _ => Vec::new(),
    };

    Ok(api::NetworkFlowQueryResponse {
        device_id: device_id.as_str().to_owned(),
        traffic_id: traffic_id.to_owned(),
        operation: query.operation,
        active: retained.active,
        dropped_event_count: retained.dropped_count,
        flows,
        events,
        schemas,
        metadata: metadata(correlation_id, version),
    })
}

fn flow_summary(flow_id: &str, events: &[&NetworkEvent]) -> api::NetworkFlowSummary {
    use api::NetworkFlowSummaryEventKindsItem as Item;

    let request = events.iter().find(|event| event.kind == NetworkEventKind::Request);
    let response = events.iter().rfind(|event| event.kind == NetworkEventKind::Response);
    // Listed in the order of their wire text.
    let kinds: BTreeSet<&str> = events
        .iter()
        .map(|event| match event.kind {
            NetworkEventKind::Request => "request",
            NetworkEventKind::Response => "response",
            NetworkEventKind::Timing => "timing",
            NetworkEventKind::Error => "error",
        })
        .collect();
    api::NetworkFlowSummary {
        flow_id: flow_id.to_owned(),
        observed_at: events.last().map_or_else(|| "unknown".to_owned(), |event| event.observed_at.clone()),
        method: request.and_then(|event| event.method.clone()),
        url: request.and_then(|event| event.url.as_deref()).map(redacted_url),
        status: response.and_then(|event| event.status),
        event_kinds: kinds
            .into_iter()
            .map(|kind| match kind {
                "request" => Item::Request,
                "response" => Item::Response,
                "timing" => Item::Timing,
                _ => Item::Error,
            })
            .collect(),
    }
}

fn event_detail(event: &NetworkEvent) -> TrailResult<api::NetworkFlowEventDetail> {
    use api::NetworkFlowEventDetailFailureKind as Kind;
    use api::NetworkFlowEventDetailFailureStage as Stage;
    use trail_network::{NetworkFailureKind, NetworkFailureStage};

    same_names!(fn detail_kind(NetworkEventKind) -> api::NetworkFlowEventDetailKind {
        Request, Response, Timing, Error,
    });
    Ok(api::NetworkFlowEventDetail {
        kind: detail_kind(event.kind),
        observed_at: event.observed_at.clone(),
        monotonic_nanoseconds: event
            .monotonic_nanoseconds
            .map(|value| exact_int(value, "networkFlow.monotonicNanoseconds"))
            .transpose()?,
        method: event.method.clone(),
        url: event.url.as_deref().map(redacted_url),
        status: event.status,
        status_text: event.status_text.clone(),
        body: event.body.as_ref().map(body_summary),
        timing: event.timing.as_ref().map(network_timing),
        failure_stage: event.failure_stage.map(|stage| match stage {
            NetworkFailureStage::Request => Stage::Request,
            NetworkFailureStage::Response => Stage::Response,
            NetworkFailureStage::Connect => Stage::Connect,
            NetworkFailureStage::Tls => Stage::Tls,
            NetworkFailureStage::Proxy => Stage::Proxy,
            NetworkFailureStage::Unknown => Stage::Unknown,
        }),
        failure_kind: event.failure_kind.map(|kind| match kind {
            NetworkFailureKind::Dns => Kind::Dns,
            NetworkFailureKind::Connection => Kind::Connection,
            NetworkFailureKind::Tls => Kind::Tls,
            NetworkFailureKind::Timeout => Kind::Timeout,
            NetworkFailureKind::Cancelled => Kind::Cancelled,
            NetworkFailureKind::Proxy => Kind::Proxy,
            NetworkFailureKind::Unknown => Kind::Unknown,
        }),
        error_code: event.error_code.clone(),
        error_message: event.error_message.clone(),
    })
}

/// A flow query's body summary: sizes and media type only, never the content reference.
fn body_summary(body: &NetworkBodySummary) -> api::NetworkBodySummary {
    api::NetworkBodySummary {
        byte_count: body.byte_count,
        captured_byte_count: body.captured_byte_count,
        truncated: body.truncated,
        content_type: body.content_type.clone(),
        reference: None,
    }
}

fn body_schemas(events: &[&NetworkEvent]) -> Vec<api::NetworkBodySchemaSummary> {
    use api::NetworkBodySchemaSummaryDirection as Direction;

    [(Direction::Request, NetworkEventKind::Request), (Direction::Response, NetworkEventKind::Response)]
        .into_iter()
        .map(|(direction, kind)| {
            let event = events.iter().rfind(|event| event.kind == kind);
            api::NetworkBodySchemaSummary {
                direction,
                content_type: event.and_then(|event| event.body.as_ref()).and_then(|body| body.content_type.clone()),
                schema_available: false,
                reason: api::NetworkBodySchemaSummaryReason::BodyNotRetained,
            }
        })
        .collect()
}

/// A URL without its user, password, query and fragment. Characters a URL cannot hold are
/// percent-encoded; a text that is not a URL becomes `redacted-invalid-url`.
fn redacted_url(raw: &str) -> String {
    const INVALID: &str = "redacted-invalid-url";
    let without_fragment = raw.split('#').next().unwrap_or_default();
    let text = without_fragment.split('?').next().unwrap_or_default();

    // A colon before the first slash ends the scheme.
    let (scheme, rest) = match text.find([':', '/']) {
        Some(index) if text[index..].starts_with(':') => {
            let scheme = &text[..index];
            let mut characters = scheme.chars();
            let valid = characters.next().is_some_and(|c| c.is_ascii_alphabetic())
                && characters.all(|c| c.is_ascii_alphanumeric() || "+-.".contains(c));
            if !valid {
                return INVALID.to_owned();
            }
            (&text[..=index], &text[index + 1..])
        }
        _ => ("", text),
    };
    let mut result = scheme.to_owned();
    let path = match rest.strip_prefix("//") {
        Some(rest) => {
            let end = rest.find('/').unwrap_or(rest.len());
            let (authority, path) = rest.split_at(end);
            let host = authority.rsplit('@').next().unwrap_or_default();
            // The port follows the last colon outside an IPv6 literal's brackets.
            let after_brackets = host.rfind(']').map_or(host, |index| &host[index + 1..]);
            if let Some((_, port)) = after_brackets.rsplit_once(':')
                && !port.bytes().all(|byte| byte.is_ascii_digit())
            {
                return INVALID.to_owned();
            }
            result.push_str("//");
            encode_into(&mut result, host);
            path
        }
        None => rest,
    };
    encode_into(&mut result, path);
    result
}

fn encode_into(result: &mut String, text: &str) {
    use std::fmt::Write as _;

    for byte in text.bytes() {
        if byte.is_ascii_graphic() && !b"<>\"{}|\\^`".contains(&byte) {
            result.push(char::from(byte));
        } else {
            // Writing to a String cannot fail.
            let _ = write!(result, "%{byte:02X}");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::redacted_url;

    #[test]
    fn a_url_loses_its_credentials_query_and_fragment() {
        assert_eq!(
            redacted_url(concat!("https://ada:secret", "@", "api.example.com:8443/v1/items?token=1#top")),
            "https://api.example.com:8443/v1/items"
        );
        assert_eq!(redacted_url("/v1/items?token=1"), "/v1/items");
        assert_eq!(redacted_url("http://[::1]:80/a b"), "http://[::1]:80/a%20b");
    }

    #[test]
    fn a_text_that_is_not_a_url_is_replaced() {
        assert_eq!(redacted_url("http://host:port/"), "redacted-invalid-url");
        assert_eq!(redacted_url("1:2"), "redacted-invalid-url");
    }
}
