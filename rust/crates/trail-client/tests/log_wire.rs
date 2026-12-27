//! A log backfill as it crosses the wire, and the answers the client refuses.

use crate::support;

use serde_json::{Value, json};
use support::{FakeDaemon, Raw, failure, metadata};
use trail_api::{ClientKind, LogBackfillScope, ProtocolVersion};
use trail_client::{TrailClient, TrailClientErrorCode as Code, TrailClientResult};
use trail_client_models::{LogBackfillResult, LogSeverity, Timestamp};

const DEVICE: &str = "ios-simulator:11111111-2222-3333-4444-555555555555";
const APPLICATION: &str = "com.example.Sample";

fn entry(raw: &str, message: &str, process_id: i64) -> Value {
    json!({
        "raw": raw,
        "sourceTimestamp": "2026-08-02T13:00:00Z",
        "sourceLevel": "default",
        "severity": "info",
        "message": message,
        "tag": "Trail",
        "process": "Sample",
        "subsystem": "com.example.Sample",
        "category": "lifecycle",
        "processId": process_id,
        "threadId": 4,
    })
}

fn sample_entry() -> Value {
    entry(r#"{"eventMessage":"Loaded"}"#, "Loaded", 103)
}

fn diagnostic() -> Value {
    json!({
        "code": "source_limited",
        "message": "The source omitted older lines.",
        "fields": [{ "key": "source", "value": "unified-log" }],
    })
}

fn backfill() -> Value {
    json!({
        "deviceId": DEVICE,
        "sessionId": "session-logs",
        "generation": 7,
        "scope": "application",
        "applicationId": APPLICATION,
        "limit": 17,
        "lookbackSeconds": 45,
        "entries": [sample_entry()],
        "truncated": false,
        "droppedLineCount": 0,
        "diagnostics": [diagnostic()],
        "metadata": metadata(),
    })
}

fn changed(change: impl FnOnce(&mut Value)) -> Value {
    let mut answer = backfill();
    change(&mut answer);
    answer
}

async fn answering(status: u16, answer: Value) -> FakeDaemon {
    FakeDaemon::start(move |_, _| (status, answer.clone())).await
}

fn test_client(daemon: &FakeDaemon, instance: &str) -> TrailClient {
    let (mut client, _) = daemon.client();
    client.client_kind = ClientKind::Test;
    client.client_instance_id = instance.to_owned();
    client
}

async fn read(client: &TrailClient, device: &str) -> TrailClientResult<LogBackfillResult> {
    client.read_log_backfill(device, LogBackfillScope::Application, Some(APPLICATION), 17, 45, None).await
}

fn current_protocol() -> Value {
    serde_json::to_value(ProtocolVersion::CURRENT).unwrap()
}

#[tokio::test]
async fn a_log_backfill_maps_its_exact_request_identity_and_bounded_result() {
    let daemon = answering(200, backfill()).await;
    let (mut client, _) = daemon.client();
    client.client_instance_id = "cli-log-backfill".to_owned();

    let result = read(&client, DEVICE).await.unwrap();

    let request = daemon.requests().remove(0);
    assert_eq!(request.header("X-Trail-Protocol-Version"), Some(ProtocolVersion::CURRENT.to_string().as_str()));
    assert_eq!(
        request.body,
        json!({
            "deviceId": DEVICE,
            "clientKind": "cli",
            "clientInstanceId": "cli-log-backfill",
            "scope": "application",
            "applicationId": APPLICATION,
            "limit": 17,
            "lookbackSeconds": 45,
        })
    );
    assert_eq!(result.device_id, DEVICE);
    assert_eq!(result.session_id, "session-logs");
    assert_eq!(result.generation, 7);
    assert_eq!(result.scope, trail_client_models::LogBackfillScope::Application);
    assert_eq!(result.application_id.as_deref(), Some(APPLICATION));
    assert_eq!(result.limit, 17);
    assert_eq!(result.lookback_seconds, 45);
    assert_eq!(result.entries.len(), 1);
    assert_eq!(result.entries[0].severity, LogSeverity::Info);
    assert_eq!(result.entries[0].process_id, Some(103));
    assert_eq!(result.diagnostics[0].code, "source_limited");
    assert_eq!(serde_json::to_value(result.metadata.protocol_version).unwrap(), current_protocol());
}

#[tokio::test]
async fn a_log_backfill_keeps_its_coverage_start_and_has_none_when_absent() {
    let partial = answering(200, changed(|answer| answer["coverageStart"] = json!("2026-09-21T14:13:20Z"))).await;
    let with_coverage = read(&test_client(&partial, "test-coverage"), DEVICE).await.unwrap();
    assert_eq!(with_coverage.coverage_start, Timestamp::from_unix_seconds(1_790_000_000));

    let plain = answering(200, backfill()).await;
    let without = read(&test_client(&plain, "test-coverage"), DEVICE).await.unwrap();
    assert_eq!(without.coverage_start, None);
}

#[tokio::test]
async fn a_device_selector_resolves_to_the_canonical_log_backfill_identity() {
    let daemon = answering(200, backfill()).await;

    let result = read(&test_client(&daemon, "test-log-selector"), "@started").await.unwrap();

    assert_eq!(result.device_id, DEVICE);
    assert_eq!(daemon.last_body()["deviceId"], json!("@started"));
}

#[tokio::test]
async fn a_log_backfill_answered_in_another_protocol_is_a_protocol_mismatch() {
    assert_ne!(ProtocolVersion::CURRENT.to_string(), "0.2");
    let answer = changed(|answer| answer["metadata"]["protocolVersion"] = json!({ "major": 0, "minor": 2 }));
    let daemon = FakeDaemon::start_raw(move |_, _| {
        let mut raw = Raw::json(200, &answer);
        raw.headers.push(("X-Trail-Protocol-Version", "0.2".to_owned()));
        Some(raw)
    })
    .await;

    let error = read(&test_client(&daemon, "test-log-wire"), DEVICE).await.unwrap_err();

    assert_eq!(error.code, Code::ProtocolMismatch);
}

#[tokio::test]
async fn log_metadata_must_equal_the_selected_protocol_header() {
    let answer = changed(|answer| answer["metadata"]["protocolVersion"] = json!({ "major": 0, "minor": 2 }));
    let daemon = answering(200, answer).await;

    let error = read(&test_client(&daemon, "test-log-wire"), DEVICE).await.unwrap_err();

    assert_eq!(error.code, Code::ProtocolMismatch);
    assert_eq!(error.message, "The daemon response metadata selected an incompatible protocol version.");
    let details: Vec<(&str, &str)> =
        error.details.iter().map(|detail| (detail.key.as_str(), detail.value.as_str())).collect();
    let requested = ProtocolVersion::CURRENT.to_string();
    assert_eq!(details, [("requested", requested.as_str()), ("received", "0.2")]);
}

#[tokio::test]
async fn a_log_backfill_answer_for_another_request_is_refused() {
    let mismatches = [
        changed(|answer| {
            answer["scope"] = json!("device");
            answer.as_object_mut().unwrap().remove("applicationId");
        }),
        changed(|answer| answer["applicationId"] = json!("com.example.Other")),
        changed(|answer| answer["limit"] = json!(16)),
        changed(|answer| answer["lookbackSeconds"] = json!(44)),
    ];
    for answer in mismatches {
        let daemon = answering(200, answer.clone()).await;
        let error = read(&test_client(&daemon, "test-log-wire"), DEVICE).await.unwrap_err();
        assert_eq!(error.code, Code::ProtocolMismatch, "{answer}");
    }
}

#[tokio::test]
async fn malformed_log_output_is_refused_before_it_reaches_the_public_model() {
    let entries = |entries: Vec<Value>| changed(|answer| answer["entries"] = Value::Array(entries));
    let largest = entry(&"x".repeat(256 * 1_024), "Loaded", 103);
    let mut aggregate = vec![largest; 64];
    aggregate.push(entry("x", "Loaded", 103));
    let corruptions: [(&str, Value); 10] = [
        ("empty raw", entries(vec![entry("", "Loaded", 103)])),
        ("oversized raw", entries(vec![entry(&"x".repeat(256 * 1_024 + 1), "Loaded", 103)])),
        (
            "excess aggregate raw bytes",
            changed(|answer| {
                answer["limit"] = json!(65);
                answer["entries"] = Value::Array(aggregate);
            }),
        ),
        ("oversized message", entries(vec![entry("x", &"x".repeat(128 * 1_024 + 1), 103)])),
        ("negative process ID", entries(vec![entry("x", "Loaded", -1)])),
        ("excess entries", entries(vec![sample_entry(); 18])),
        ("excess diagnostics", changed(|answer| answer["diagnostics"] = Value::Array(vec![diagnostic(); 33]))),
        ("truncation without dropped lines", changed(|answer| answer["truncated"] = json!(true))),
        ("dropped lines without truncation", changed(|answer| answer["droppedLineCount"] = json!(1))),
        (
            "invalid diagnostic",
            changed(|answer| {
                answer["diagnostics"] = json!([{ "code": "", "message": "Missing code.", "fields": [] }]);
            }),
        ),
    ];
    for (label, answer) in corruptions {
        let limit = answer["limit"].as_i64().unwrap();
        let daemon = answering(200, answer).await;
        // The request asks for what the answer echoes, so only the output itself is wrong.
        let error = test_client(&daemon, "test-log-wire")
            .read_log_backfill(DEVICE, LogBackfillScope::Application, Some(APPLICATION), limit, 45, None)
            .await
            .unwrap_err();
        assert_eq!(error.code, Code::ProtocolMismatch, "{label}");
    }
}

#[tokio::test]
async fn a_log_backfill_keeps_the_daemons_typed_error() {
    let mut answer = failure("application_not_running", "The application is not running.");
    answer["error"]["correlationId"] = json!("corr-log-error");
    answer["error"]["details"] = json!([{ "key": "applicationId", "value": APPLICATION }]);
    let daemon = answering(409, answer).await;

    let error = read(&test_client(&daemon, "test-log-wire"), DEVICE).await.unwrap_err();

    assert_eq!(error.code, Code::ApplicationNotRunning);
    assert_eq!(error.correlation_id, "corr-log-error");
}
