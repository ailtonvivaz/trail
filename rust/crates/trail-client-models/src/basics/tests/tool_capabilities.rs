//! A tool capability report is taken from the daemon only in its canonical form.

use serde_json::{Value, json};

use crate::*;

fn operations(ids: &[&str]) -> Value {
    ids.iter().map(|id| json!({ "operationId": id, "status": "ready" })).collect()
}

fn report() -> Value {
    let limited = json!({
        "code": "metrics_limited",
        "message": "Only process metrics are available.",
        "fields": []
    });
    let limited_operation = json!({
        "code": "metrics_limited_operation",
        "message": "Only process metrics are available for this operation.",
        "fields": []
    });
    json!({
        "providerId": "ios-simulator-tools",
        "deviceId": "ios-simulator:device-1",
        "sessionId": "session-tools",
        "generation": 3,
        "capabilities": [
            { "capabilityId": "logs", "status": "ready", "operations": operations(&["backfill", "follow"]) },
            {
                "capabilityId": "performance",
                "status": "degraded",
                "operations": [{ "operationId": "sample", "status": "degraded", "diagnostic": limited_operation }],
                "diagnostic": limited
            }
        ],
        "metadata": {
            "protocolVersion": {
                "major": TrailProtocolVersion::CURRENT.major,
                "minor": TrailProtocolVersion::CURRENT.minor
            },
            "correlationId": "corr-tools"
        }
    })
}

fn read(value: Value) -> Result<ToolCapabilityReport, TrailClientError> {
    let answer: trail_api::ToolCapabilitiesResponse = serde_json::from_value(value).unwrap();
    ToolCapabilityReport::try_from(answer)
}

fn refusal(change: impl FnOnce(&mut Value)) -> TrailClientErrorCode {
    let mut value = report();
    change(&mut value);
    read(value).unwrap_err().code
}

#[test]
fn tool_capability_discovery_maps_the_report() {
    let report = read(report()).unwrap();

    assert_eq!(report.provider_id, "ios-simulator-tools");
    assert_eq!(report.generation, 3);
    let ids: Vec<ToolCapabilityId> = report.capabilities.iter().map(|capability| capability.capability_id).collect();
    assert_eq!(ids, [ToolCapabilityId::Logs, ToolCapabilityId::Performance]);
    let logs: Vec<&str> =
        report.capabilities[0].operations.iter().map(|operation| operation.operation_id.as_str()).collect();
    assert_eq!(logs, ["backfill", "follow"]);
    let sample = &report.capabilities[1].operations[0];
    assert_eq!(sample.operation_id, "sample");
    assert_eq!(sample.status, ToolCapabilityStatus::Degraded);
    let diagnostic = sample.diagnostic.as_ref().map(|diagnostic| diagnostic.code.as_str());
    assert_eq!(diagnostic, Some("metrics_limited_operation"));
}

#[test]
fn a_non_canonical_or_incomplete_operation_list_is_refused() {
    for ids in [&["follow", "backfill"][..], &["backfill", "backfill"], &[""], &[], &[" backfill", "follow"]] {
        let code = refusal(|report| report["capabilities"][0]["operations"] = operations(ids));
        assert_eq!(code, TrailClientErrorCode::ProtocolMismatch, "{ids:?}");
    }
}

#[test]
fn a_degraded_operation_requires_a_diagnostic() {
    let code = refusal(|report| {
        report["capabilities"][0]["operations"] = json!([{ "operationId": "backfill", "status": "degraded" }]);
    });
    assert_eq!(code, TrailClientErrorCode::ProtocolMismatch);
}

#[test]
fn a_capability_status_must_match_its_operations() {
    let code = refusal(|report| report["capabilities"][0]["status"] = json!("degraded"));
    assert_eq!(code, TrailClientErrorCode::ProtocolMismatch);
}

#[test]
fn an_unavailable_capability_requires_its_own_diagnostic() {
    let diagnostic =
        json!({ "code": "operation_unavailable", "message": "The operation is unavailable.", "fields": [] });
    let code = refusal(|report| {
        report["capabilities"][0] = json!({
            "capabilityId": "logs",
            "status": "unavailable",
            "operations": [{ "operationId": "backfill", "status": "unavailable", "diagnostic": diagnostic }]
        });
    });
    assert_eq!(code, TrailClientErrorCode::ProtocolMismatch);
}

#[test]
fn a_whitespace_padded_provider_identity_is_refused() {
    let code = refusal(|report| report["providerId"] = json!(" ios-simulator-tools"));
    assert_eq!(code, TrailClientErrorCode::ProtocolMismatch);
}
