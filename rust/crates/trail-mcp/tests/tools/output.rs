//! `get_screen`, `take_screenshot` and `snapshot`.

use std::sync::Arc;

use base64::Engine;
use serde_json::{Value, json};
use trail_client_models::*;

use crate::tools::daemon::{FakeDaemon, Handlers, Invocation, Server, metadata, model, tool};
use crate::tools::fixtures;

const APPLICATION: &str = "dev.trail.app";
const NAMES: [&str; 3] = ["get_screen", "take_screenshot", "snapshot"];

fn output_metadata() -> ResponseMetadata {
    let mut wire = metadata();
    wire["correlationId"] = json!("correlation-output");
    model(wire)
}

fn geometry_wire() -> Value {
    json!({
        "viewportInScreenPoints": { "x": 0, "y": 0, "width": 390, "height": 844 },
        "pixelSize": { "width": 1170, "height": 2532 },
        "scale": 3,
        "orientation": "portrait",
        "devicePhysicalOrientation": "portrait",
    })
}

fn screen_info(geometry: Value) -> ScreenInfo {
    model(json!({
        "deviceId": "device-b",
        "geometry": geometry,
        "sessionId": "session-output",
        "generation": 4,
        "capturedAtMonotonicNanoseconds": 20,
        "metadata": output_metadata(),
    }))
}

const PNG: [u8; 8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];

fn screen_capture() -> ScreenCapture {
    ScreenCapture {
        device_id: "device-a".into(),
        png: PNG.to_vec(),
        geometry: model(geometry_wire()),
        sha256: "a".repeat(64),
        session_id: "session-output".into(),
        generation: 4,
        captured_at_monotonic_nanoseconds: 20,
        metadata: output_metadata(),
    }
}

fn snapshot(device_id: &str, application_id: &str) -> PerceptionSnapshot {
    model(json!({
        "snapshotId": "snapshot-output",
        "projection": "agent",
        "deviceId": device_id,
        "applicationId": application_id,
        "geometry": geometry_wire(),
        "quality": "complete",
        "truncated": false,
        "omittedElementCount": 0,
        "elements": [{
            "elementId": "element-0",
            "stableId": "stable-0",
            "index": 0,
            "depth": 0,
            "role": "application",
            "platformRole": "Application",
            "frameInScreenPoints": { "x": 0, "y": 0, "width": 390, "height": 844 },
            "enabled": true,
        }],
        "sessionId": "session-output",
        "generation": 4,
        "mutationSequence": 7,
        "capturedAtMonotonicNanoseconds": 20,
        "semanticFingerprint": "b".repeat(64),
        "metadata": output_metadata(),
    }))
}

fn daemon() -> Arc<FakeDaemon> {
    FakeDaemon::new(Handlers {
        screen_info: Some(Box::new(|_| Ok(screen_info(geometry_wire())))),
        capture_screen_image: Some(Box::new(|_| Ok(screen_capture()))),
        capture_perception_snapshot: Some(Box::new(|_| Ok(snapshot("device-b", APPLICATION)))),
        ..Handlers::default()
    })
}

#[test]
fn the_catalog_is_ordered_closed_and_read_only() {
    let published: Vec<String> = trail_mcp::catalog::current()
        .into_iter()
        .map(|tool| tool.name)
        .filter(|name| NAMES.contains(&name.as_str()))
        .collect();
    assert_eq!(published, NAMES);
    for name in NAMES {
        let tool = tool(name);
        assert!(tool.annotations.read_only_hint, "{name}");
        assert!(!tool.annotations.open_world_hint, "{name}");
        assert_eq!(tool.input_schema["additionalProperties"], false, "{name}");
        // One closed brief answer per tool (no detail).
        let output = tool.output_schema.unwrap();
        let branches = output["anyOf"].as_array().cloned().unwrap_or_else(|| vec![output.clone()]);
        for branch in branches {
            assert_eq!(branch["additionalProperties"], false, "{name}");
        }
    }
    let perception = tool("snapshot");
    assert!(perception.input_schema.get("required").is_none());
    // The brief's `elements` (format: full) carry the bounded agent projection.
    let output = perception.output_schema.unwrap();
    assert!(output.get("anyOf").is_none());
    assert_eq!(output["properties"]["elements"]["maxItems"], 128);
    assert!(output["properties"].get("omitted").is_some());
    assert_eq!(output["properties"]["elements"]["items"]["additionalProperties"], false);
}

#[test]
fn perception_input_and_wait_publish_the_same_brief_screen_schema() {
    let mut brief = tool("snapshot").output_schema.unwrap();
    let root = brief.as_object_mut().unwrap();
    root.remove("$schema");
    root["properties"].as_object_mut().unwrap().remove("userDecision");
    for name in ["tap", "wait_for_screen_change"] {
        assert_eq!(tool(name).output_schema.unwrap()["properties"]["screen"], brief, "{name}");
    }
    // Only `app` is required: a key at its default value is absent.
    assert_eq!(brief["required"], json!(["app"]));
    for key in ["lines", "elements", "keyboard", "presence", "readiness", "truncated", "omitted"] {
        assert!(brief["properties"].get(key).is_some(), "{key}");
    }
    assert!(brief["properties"]["elements"]["items"]["properties"].get("parentElementId").is_none());
}

#[tokio::test]
async fn format_full_swaps_the_lines_for_the_elements_of_the_brief() {
    let mut server = Server::start(daemon(), None).await;
    let arguments = json!({ "deviceId": "device-b", "applicationId": APPLICATION, "format": "full" });
    let result = server.call("snapshot", arguments).await;
    let object = result.output().as_object().unwrap();
    assert_eq!(object["app"], APPLICATION);
    assert_eq!(object["elements"].as_array().unwrap().len(), 1);
    assert!(!object.contains_key("lines"));
    assert!(!object.contains_key("snapshotId"));
}

#[tokio::test]
async fn detail_is_not_an_accepted_argument() {
    let mut server = Server::start(daemon(), None).await;
    server.call("snapshot", json!({ "applicationId": APPLICATION, "detail": "full" })).await.refusal();
    server.call("get_screen", json!({ "detail": "full" })).await.refusal();
}

#[tokio::test]
async fn dispatches_each_operation_to_the_selected_device_and_application() {
    let daemon = daemon();
    let mut server = Server::start(daemon.clone(), Some("device-a")).await;
    let info = server.call("get_screen", json!({ "deviceId": "device-b" })).await;
    let screenshot = server.call("take_screenshot", json!({ "resolution": "native" })).await;
    let arguments = json!({ "deviceId": "device-b", "applicationId": APPLICATION });
    let perception = server.call("snapshot", arguments).await;

    // Brief by default: the viewport, the scale and the orientation.
    let expected_info = serde_json::to_value(ScreenInfoBrief::from(&screen_info(geometry_wire()))).unwrap();
    assert_eq!(info.output(), &expected_info);
    // The screen as lines in the structure, one summary line of text.
    let expected_snapshot = snapshot("device-b", APPLICATION);
    let brief = serde_json::to_value(ScreenBrief::new(&expected_snapshot, PerceptionFormat::Compact)).unwrap();
    assert_eq!(perception.output(), &brief);
    assert_eq!(
        perception.result["content"],
        json!([{ "type": "text", "text": PerceptionCompactRenderer::summary(&expected_snapshot) }])
    );
    assert_eq!(
        daemon.invocations(),
        [
            Invocation::ScreenInfo { device_id: "device-b".into() },
            Invocation::CaptureScreenImage { device_id: "device-a".into() },
            Invocation::CapturePerceptionSnapshot {
                device_id: "device-b".into(),
                application_id: Some(APPLICATION.into()),
            },
        ]
    );
    let shot = screenshot.output().as_object().unwrap();
    assert_eq!(shot["sha256"], json!("a".repeat(64)));
    assert_eq!(shot["geometry"], serde_json::to_value(screen_capture().geometry).unwrap());
    assert!(!shot.contains_key("png"));
}

#[tokio::test]
async fn screen_info_and_perception_outputs_conform_to_the_closed_schemas() {
    let daemon = FakeDaemon::new(Handlers {
        screen_info: Some(Box::new(|_| Ok(screen_info(fixtures::full_geometry())))),
        capture_perception_snapshot: Some(Box::new(|_| {
            Ok(model(fixtures::full_snapshot_wire("device-b", APPLICATION)))
        })),
        ..Handlers::default()
    });
    let mut server = Server::start(daemon, Some("device-a")).await;
    // `Server::call` checks a successful answer against the tool's output schema.
    server.call("get_screen", json!({})).await.output();
    server.call("snapshot", json!({ "applicationId": APPLICATION })).await.output();
    server.call("snapshot", json!({ "applicationId": APPLICATION, "format": "full" })).await.output();
}

#[tokio::test]
async fn a_screenshot_carries_the_png_once_as_an_image_and_no_bytes_in_the_structure() {
    let mut server = Server::start(daemon(), Some("device-a")).await;
    let result = server.call("take_screenshot", json!({ "resolution": "native" })).await;
    let base64 = base64::engine::general_purpose::STANDARD.encode(PNG);
    let image = json!({ "type": "image", "data": base64, "mimeType": "image/png" });
    let content = result.result["content"].as_array().unwrap();
    assert_eq!(content.iter().filter(|block| **block == image).count(), 1);
    let structured = result.output().to_string();
    assert!(!structured.contains(&base64));
    assert!(!structured.contains("png"));
    assert!(structured.contains(&"a".repeat(64)));
}

#[tokio::test]
async fn one_request_reads_the_focused_surface_without_an_application() {
    let daemon = daemon();
    let mut server = Server::start(daemon.clone(), None).await;
    server.call("snapshot", json!({ "deviceId": "device-a" })).await.output();
    assert_eq!(
        daemon.invocations(),
        [Invocation::CapturePerceptionSnapshot { device_id: "device-a".into(), application_id: None }]
    );
}

#[tokio::test]
async fn perception_rejects_unknown_arguments_before_device_lookup() {
    let daemon = daemon();
    let mut server = Server::start(daemon.clone(), None).await;
    let result = server.call("snapshot", json!({ "applicationId": APPLICATION, "cache": true })).await;
    assert_eq!(result.refusal(), "Unknown argument: cache.");
    assert_eq!(daemon.invocations(), []);
}
