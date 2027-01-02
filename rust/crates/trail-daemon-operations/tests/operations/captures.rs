//! The Capture gallery over the routes, on a host without a media codec.

use serde_json::{Value, json};
use trail_base::TrailErrorCode;

use crate::support::{DEVICE, Daemon, client};

async fn image(daemon: &Daemon) -> Value {
    let body = client(json!({ "deviceId": DEVICE, "kind": "image" }));
    daemon.json("startCapture", &body).await["capture"].clone()
}

#[tokio::test]
async fn a_full_page_keeps_its_viewport_in_the_gallery_without_guessing_edges_on_one_frame() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/122
    let daemon = Daemon::new();
    let body = client(json!({ "deviceId": DEVICE, "kind": "image", "fullPage": true,
        "applicationId": crate::support::APPLICATION }));
    let taken = daemon.json("startCapture", &body).await;
    let listed = daemon.json("listCaptures", &json!({ "deviceId": DEVICE, "kind": "image" })).await;
    let page = &listed["captures"][0]["image"];
    assert_eq!(page, &taken["capture"]["image"]);
    assert_eq!(page["viewportHeight"], 400);
    assert_eq!(page["pageCount"], 1);
    assert!(page.get("fixedTopHeight").is_none() && page.get("fixedBottomHeight").is_none());
    assert!(image(&daemon).await["image"].get("viewportHeight").is_none());
}

#[tokio::test]
async fn a_full_page_refuses_to_scroll_a_different_application() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/122
    let daemon = Daemon::new();
    let body = client(json!({ "deviceId": DEVICE, "kind": "image", "fullPage": true,
        "applicationId": "com.example.background" }));
    let error = daemon.refusal("startCapture", &body).await;
    assert_eq!(error.code, TrailErrorCode::ApplicationNotForeground);
    assert_eq!(daemon.json("listCaptures", &json!({})).await["captures"], json!([]));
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
async fn captures_of_an_app_instance_that_ended_are_still_listed_by_its_id() {
    let daemon = Daemon::new();
    let id = format!("ios-instance:{}", "a".repeat(32));
    assert_eq!(daemon.json("listCaptures", &json!({ "deviceId": id })).await["captures"], json!([]));
}

#[tokio::test]
async fn image_metadata_is_protected_after_the_request_and_session_finish() {
    let daemon = Daemon::new();
    let taken = image(&daemon).await;
    assert_eq!(taken["phase"], "ready");
    assert!(daemon.application.session_snapshots().unwrap().iter().all(|session| session.refcount == 0));
    let error = daemon.application.retire_if_idle().map(|_| ()).unwrap_err();
    assert_eq!(error.detail_value("reason"), Some("daemon_busy"));
}

#[tokio::test]
async fn startup_preview_refresh_cannot_start_after_admission_closes() {
    let daemon = Daemon::new();
    let shutdown = daemon.application.retire_if_idle().unwrap();
    let error = daemon.application.refresh_stale_previews().await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DaemonUnavailable);
    shutdown.await;
}

#[tokio::test]
async fn replacement_leaves_an_active_video_recording_until_its_owner_stops_it() {
    let daemon = Daemon::with_video();
    let start = client(json!({ "kind": "video", "deviceSound": false }));
    let capture = daemon.json("startCapture", &start).await["capture"].clone();
    assert_eq!(capture["phase"], "recording");
    let error = daemon.application.retire_if_idle().map(|_| ()).unwrap_err();
    assert_eq!(error.detail_value("reason"), Some("daemon_busy"));
    let reference = json!({ "captureId": capture["captureId"] });
    assert_eq!(daemon.json("readCapture", &reference).await["capture"]["phase"], "recording");
    assert_eq!(daemon.json("stopCapture", &reference).await["capture"]["phase"], "ready");
}

#[tokio::test]
async fn an_export_whose_caller_disconnected_blocks_replacement_through_its_receipt() {
    // Import a completed package from another daemon. Only the source owns the image's deferred
    // metadata writer, so a busy exporting daemon can only be protecting the export itself.
    let source = Daemon::new();
    let taken = image(&source).await;
    let daemon = Daemon::new();
    let imported = daemon.json("importCapture", &json!({ "path": taken["path"] })).await;
    assert_eq!(imported["imported"], true);
    let reference = json!({ "captureId": taken["captureId"] });
    // The first poll hands the export to its own task. This current-thread runtime cannot run the
    // task until the test yields, even after the caller abandons its request.
    let mut request = Box::pin(daemon.serve("exportCapture", &reference));
    assert!(futures_util::poll!(&mut request).is_pending());
    drop(request);
    let error = daemon.application.retire_if_idle().map(|_| ()).unwrap_err();
    assert_eq!(error.detail_value("reason"), Some("daemon_busy"));
    let mut changes = daemon.application.capture_changes();
    loop {
        let capture = daemon.json("readCapture", &reference).await;
        if capture["capture"]["exports"][0]["phase"] != "rendering" {
            // This host has no media codec, so the export records a failure.
            assert_eq!(capture["capture"]["exports"][0]["phase"], "failed");
            break;
        }
        changes.next().await.unwrap();
    }
    daemon.application.retire_if_idle().unwrap().await;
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
