//! The Capture gallery over the routes, on a host without a media codec.

use serde_json::{Value, json};
use trail_base::TrailErrorCode;

use crate::support::{DEVICE, Daemon, client};

async fn image(daemon: &Daemon) -> Value {
    let body = client(json!({ "deviceId": DEVICE, "kind": "image" }));
    daemon.json("startCapture", &body).await["capture"].clone()
}

#[tokio::test]
async fn an_image_is_saved_listed_read_imported_and_deleted() {
    let daemon = Daemon::new();
    let taken = image(&daemon).await;
    let id = taken["captureId"].as_str().unwrap().to_owned();
    assert_eq!(taken["phase"], "ready");

    let listed = daemon.json("listCaptures", &json!({ "deviceId": DEVICE, "kind": "image" })).await;
    assert_eq!(listed["captures"][0]["captureId"], id.as_str());
    assert_eq!(daemon.json("listCaptures", &json!({ "kind": "video" })).await["captures"], json!([]));

    let read = daemon.json("readCapture", &json!({ "captureId": id })).await;
    let package = read["capture"]["path"].as_str().unwrap().to_owned();
    assert_eq!(daemon.json("importCapture", &json!({ "path": package })).await["imported"], false);

    let deleted = daemon.json("deleteCaptures", &json!({ "captureIds": [id, "missing"] })).await;
    assert_eq!(deleted["deleted"], json!([id]));
    let refused = daemon.refusal("readCapture", &json!({ "captureId": id })).await;
    assert_eq!(refused.message, "The Capture does not exist.");
}

#[tokio::test]
async fn an_export_that_needs_to_draw_is_refused_on_a_host_without_a_codec() {
    let daemon = Daemon::new();
    let id = image(&daemon).await["captureId"].clone();
    let refused = daemon.refusal("exportCapture", &json!({ "captureId": id })).await;
    assert_eq!(refused.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(refused.message, "This daemon was started without what draws a Capture.");
    let read = daemon.json("readCapture", &json!({ "captureId": id })).await;
    assert_eq!(read["capture"]["exports"][0]["phase"], "failed");
}

#[tokio::test]
async fn a_view_must_be_finite_with_a_four_value_rotation() {
    let daemon = Daemon::new();
    let view = |rotation: Value| json!({ "deviceId": DEVICE, "views": [{ "hingeAngleDegrees": 90.0, "rotation": rotation, "foldTurnShare": 0.5 }] });
    let refused = daemon.refusal("appendCaptureViews", &view(json!([0.0, 0.0, 1.0]))).await;
    assert_eq!(refused.message, "A 3D view needs a finite angle, share and a 4-value rotation.");
    let accepted = daemon.json("appendCaptureViews", &view(json!([0.0, 0.0, 0.0, 1.0]))).await;
    assert_eq!(accepted["accepted"], 1);
}
