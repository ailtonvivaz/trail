//! Screenshots, Perception snapshots and Capture exports as they cross the wire.

use crate::support;

use std::time::Duration;

use serde_json::{Value, json};
use support::input::{repeated, snapshot_geometry};
use support::{FakeDaemon, Raw, failure, metadata};
use trail_api::{CaptureExportRequest, ClientKind, ProtocolVersion};
use trail_base::TrailErrorDetail;
use trail_client::{DaemonWire, TrailClient, TrailClientError, TrailClientErrorCode as Code};
use trail_client_models::{PerceptionProjection, ScreenOutputLimits, sha256_hex};

const DEVICE: &str = "ios-simulator:11111111-2222-3333-4444-555555555555";
const APPLICATION: &str = "com.example.Sample";

fn named(daemon: &FakeDaemon, kind: ClientKind, instance: &str) -> TrailClient {
    let (mut client, _) = daemon.client();
    client.client_kind = kind;
    client.client_instance_id = instance.to_owned();
    client
}

fn unconfirmed_export(export_id: &str) -> TrailClientError {
    TrailClientError::new(Code::Timeout, "Timed out waiting for the export to finish.")
        .detail("reason", "capture_export_timeout")
        .detail("exportId", export_id)
}

#[tokio::test]
async fn an_export_timeout_leaves_the_result_unconfirmed_and_never_asks_for_a_retry() {
    let daemon = FakeDaemon::start_raw(|_, _| None).await;
    let export_id = uuid::Uuid::new_v4().to_string().to_uppercase();
    let request: CaptureExportRequest =
        serde_json::from_value(json!({ "exportId": export_id, "captureId": "example" })).unwrap();
    // Long enough for the request to reach the daemon, which never answers.
    let wire = DaemonWire::new(daemon.endpoint()).with_timeout(Duration::from_millis(500));

    let error = wire.export_capture(&request).await.unwrap_err();

    assert_eq!(error, unconfirmed_export(&export_id));
    assert_eq!(daemon.requests().len(), 1);
    assert_eq!(daemon.last_body()["exportId"], json!(export_id));
}

#[tokio::test]
async fn a_refused_export_connection_still_reports_an_unavailable_daemon() {
    // A port nothing listens on: the listener is dropped before the client calls.
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let host = listener.local_addr().unwrap().to_string();
    drop(listener);
    let mut endpoint = FakeDaemon::start_raw(|_, _| None).await.endpoint();
    endpoint.base_url = format!("http://{host}");
    endpoint.canonical_host = host;
    let request: CaptureExportRequest =
        serde_json::from_value(json!({ "exportId": "export-1", "captureId": "example" })).unwrap();

    let error = DaemonWire::new(endpoint).export_capture(&request).await.unwrap_err();

    let expected = TrailClientError::new(Code::DaemonUnavailable, "The Trail daemon could not be reached.")
        .retryable(true)
        .cause(Code::Internal);
    assert_eq!(error, expected);
}

fn png(width: u32, height: u32) -> Vec<u8> {
    let mut data = vec![137, 80, 78, 71, 13, 10, 26, 10];
    data.extend_from_slice(&13_u32.to_be_bytes());
    data.extend_from_slice(b"IHDR");
    data.extend_from_slice(&width.to_be_bytes());
    data.extend_from_slice(&height.to_be_bytes());
    data.extend_from_slice(&[8, 6, 0, 0, 0]);
    data.extend_from_slice(&[0, 0, 0, 0]);
    data
}

#[derive(Debug, Clone, Copy)]
enum Corruption {
    MissingRequiredHeader,
    NonFiniteGeometry,
    IncoherentScale,
    MismatchedIhdr,
    MismatchedSha256,
    OversizedBody,
}

fn screenshot(corruption: Option<Corruption>) -> Raw {
    let mut body = png(1170, 2532);
    let mut digest = sha256_hex(&body);
    let mut viewport_width = "390";
    let mut scale = "3";
    let mut correlation = Some("corr-output");
    match corruption {
        None => {}
        Some(Corruption::MissingRequiredHeader) => correlation = None,
        Some(Corruption::NonFiniteGeometry) => viewport_width = "inf",
        Some(Corruption::IncoherentScale) => scale = "2",
        Some(Corruption::MismatchedIhdr) => {
            body = png(1169, 2532);
            digest = sha256_hex(&body);
        }
        Some(Corruption::MismatchedSha256) => digest = "0".repeat(64),
        Some(Corruption::OversizedBody) => {
            body = vec![0; ScreenOutputLimits::MAXIMUM_SCREENSHOT_BYTES + 1];
            digest = sha256_hex(&body);
        }
    }
    let mut headers = vec![
        ("Content-Type", "image/png".to_owned()),
        ("X-Trail-Device-ID", DEVICE.to_owned()),
        ("X-Trail-Session-ID", "session-output".to_owned()),
        ("X-Trail-Session-Generation", "7".to_owned()),
        ("X-Trail-Captured-At-Nanoseconds", "42".to_owned()),
        ("X-Trail-Viewport-X", "0".to_owned()),
        ("X-Trail-Viewport-Y", "0".to_owned()),
        ("X-Trail-Viewport-Width", viewport_width.to_owned()),
        ("X-Trail-Viewport-Height", "844".to_owned()),
        ("X-Trail-Pixel-Width", "1170".to_owned()),
        ("X-Trail-Pixel-Height", "2532".to_owned()),
        ("X-Trail-Screen-Scale", scale.to_owned()),
        ("X-Trail-Screen-Orientation", "portrait".to_owned()),
        ("X-Trail-Content-SHA256", digest),
    ];
    if let Some(correlation) = correlation {
        headers.push(("X-Trail-Correlation-ID", correlation.to_owned()));
    }
    Raw { status: 200, headers, body }
}

/// The canonical tree of an application and one button, or the agent's lean projection of it.
fn perception(projection: &str, parent: &str) -> Value {
    let agent = projection == "agent";
    let mut button = json!({
        "elementId": "node-1",
        "stableId": format!("stable-{}", "2".repeat(if agent { 16 } else { 64 })),
        "role": "button",
        "platformRole": "Button",
        "accessibilityIdentifier": "continue",
        "label": "Continue",
        "frameInScreenPoints": { "x": 20, "y": 40, "width": 120, "height": 44 },
        "enabled": true,
        "focused": false,
        "selected": false,
    });
    // The agent element travels lean: short identity, no index or depth.
    if !agent {
        button["parentElementId"] = json!(parent);
        button["index"] = json!(1);
        button["depth"] = json!(1);
    }
    json!({
        "snapshotId": "snapshot-output",
        "projection": projection,
        "deviceId": DEVICE,
        "applicationId": APPLICATION,
        "geometry": snapshot_geometry(),
        "quality": "complete",
        "truncated": false,
        "elements": [
            {
                "elementId": "node-0",
                "stableId": format!("stable-{}", repeated('1')),
                "index": 0,
                "depth": 0,
                "role": "application",
                "platformRole": "Application",
                "frameInScreenPoints": { "x": 0, "y": 0, "width": 390, "height": 844 },
                "enabled": true,
            },
            button,
        ],
        "sessionId": "session-output",
        "generation": 7,
        "mutationSequence": 3,
        "capturedAtMonotonicNanoseconds": 42,
        "semanticFingerprint": repeated('3'),
        "metadata": metadata(),
    })
}

async fn perceiving(answer: Value) -> FakeDaemon {
    FakeDaemon::start(move |_, _| (200, answer.clone())).await
}

#[tokio::test]
async fn an_implicit_read_sends_one_request_and_returns_the_actual_device_and_application() {
    let daemon = perceiving(perception("agent", "node-0")).await;
    let client = named(&daemon, ClientKind::Mcp, "mcp-01");
    let selector = "@session:mcp-01:@started";

    let snapshot = client.capture_agent_perception_snapshot(selector, None, &[]).await.unwrap();

    assert_eq!(daemon.requests().len(), 1);
    let body = daemon.last_body();
    assert_eq!(body["deviceId"], json!(selector));
    assert_eq!(body.get("applicationId"), None);
    assert_eq!(body["clientInstanceId"], json!("mcp-01"));
    assert_eq!(snapshot.device_id, DEVICE);
    assert_eq!(snapshot.application_id, APPLICATION);
}

#[tokio::test]
async fn output_requests_and_answers_carry_the_exact_output_identities() {
    let daemon = FakeDaemon::start_raw(|_, body| {
        Some(match body.get("projection") {
            Some(_) => Raw::json(200, &perception("agent", "node-0")),
            None if body.get("applicationId").is_some() => Raw::json(200, &perception("canonical", "node-0")),
            None => screenshot(None),
        })
    })
    .await;
    let cli = named(&daemon, ClientKind::Cli, "cli-01");
    let mcp = named(&daemon, ClientKind::Mcp, "mcp-01");

    let capture = cli.capture_screen_image(DEVICE).await.unwrap();
    let snapshot = cli.capture_perception_snapshot(DEVICE, Some(APPLICATION)).await.unwrap();
    let agent = mcp.capture_agent_perception_snapshot(DEVICE, Some(APPLICATION), &[]).await.unwrap();

    assert_eq!(capture.png, png(1170, 2532));
    assert_eq!(
        serde_json::to_value(capture.metadata.protocol_version).unwrap(),
        serde_json::to_value(ProtocolVersion::CURRENT).unwrap()
    );
    assert_eq!(capture.metadata.correlation_id, "corr-output");
    assert_eq!(capture.geometry.device_physical_orientation, None);
    assert_eq!(snapshot.application_id, APPLICATION);
    let ids: Vec<&str> = snapshot.elements.iter().map(|element| element.element_id.as_str()).collect();
    assert_eq!(ids, ["node-0", "node-1"]);
    assert_eq!(snapshot.elements[1].parent_element_id.as_deref(), Some("node-0"));
    assert_eq!(snapshot.projection, PerceptionProjection::Canonical);
    assert_eq!(agent.projection, PerceptionProjection::Agent);
    assert!(agent.elements.iter().all(|element| element.parent_element_id.is_none()));
    let depths: Vec<i64> = agent.elements.iter().map(|element| element.depth).collect();
    assert_eq!(depths, [0, 0]);
    let indexes: Vec<i64> = agent.elements.iter().map(|element| element.index).collect();
    assert_eq!(indexes, [0, 1]);
    assert_eq!(agent.elements[1].stable_id, format!("stable-{}", "2".repeat(16)));

    let sent: Vec<Value> = daemon.requests().into_iter().map(|request| request.body).collect();
    let identity =
        |kind: &str, instance: &str| json!({ "deviceId": DEVICE, "clientKind": kind, "clientInstanceId": instance });
    assert_eq!(sent[0], identity("cli", "cli-01"));
    let mut canonical = identity("cli", "cli-01");
    canonical["applicationId"] = json!(APPLICATION);
    assert_eq!(sent[1], canonical);
    let mut lean = identity("mcp", "mcp-01");
    lean["applicationId"] = json!(APPLICATION);
    lean["projection"] = json!("agent");
    assert_eq!(sent[2], lean);
}

#[tokio::test]
async fn a_screenshot_with_malformed_metadata_or_content_is_refused() {
    use Corruption::*;
    for corruption in
        [MissingRequiredHeader, NonFiniteGeometry, IncoherentScale, MismatchedIhdr, MismatchedSha256, OversizedBody]
    {
        let daemon = FakeDaemon::start_raw(move |_, _| Some(screenshot(Some(corruption)))).await;
        let client = named(&daemon, ClientKind::Test, "test-01");
        let error = client.capture_screen_image(DEVICE).await.unwrap_err();
        assert_eq!(error.code, Code::ProtocolMismatch, "{corruption:?}");
    }
}

#[tokio::test]
async fn a_screenshot_refusal_keeps_the_daemons_typed_error() {
    let mut answer = failure("application_not_foreground", "The requested application is not in the foreground.");
    answer["error"]["correlationId"] = json!("corr-error");
    answer["error"]["details"] = json!([{ "key": "applicationId", "value": APPLICATION }]);
    let daemon = FakeDaemon::start(move |_, _| (409, answer.clone())).await;
    let client = named(&daemon, ClientKind::Test, "test-01");

    let error = client.capture_screen_image(DEVICE).await.unwrap_err();

    assert_eq!(error.code, Code::ApplicationNotForeground);
    assert_eq!(error.correlation_id, "corr-error");
    assert_eq!(error.details, [TrailErrorDetail::new("applicationId", APPLICATION)]);
}

#[tokio::test]
async fn perception_refuses_a_projection_other_than_the_one_requested() {
    let daemon = perceiving(perception("agent", "node-0")).await;
    let client = named(&daemon, ClientKind::Test, "test-01");

    let error = client.capture_perception_snapshot(DEVICE, Some(APPLICATION)).await.unwrap_err();

    assert_eq!(error.code, Code::ProtocolMismatch);
    assert!(error.details.contains(&TrailErrorDetail::new("received", "agent")));
}

#[tokio::test]
async fn a_tree_whose_parent_does_not_precede_its_child_is_not_published() {
    let daemon = perceiving(perception("canonical", "node-9")).await;
    let client = named(&daemon, ClientKind::Test, "test-01");

    let error = client.capture_perception_snapshot(DEVICE, Some(APPLICATION)).await.unwrap_err();

    assert_eq!(error.code, Code::ProtocolMismatch);
}
