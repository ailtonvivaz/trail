//! The capture tools and the `trail://` state resources.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::*;
use trail_mcp::client::TrailMcpClient;
use trail_mcp::state_resources;

use crate::tools::daemon::{Outcome, metadata, model};
use crate::tools::fixtures::full_geometry;
use crate::tools::more_support::{Log, Session};

const DEVICE: &str = "ios-simulator:11111111-2222-3333-4444-555555555555";
const IMAGE_ID: &str = "01JBX3K9Q8M2T7V5C4N6R1H0ZD";
const VIDEO_ID: &str = "01JBX3M0000000000000000000";
const EXPORT_ID: &str = "00000000-0000-4000-8000-000000000001";
const PACKAGE: &str = "/tmp/does-not-exist/01JBX3K9Q8M2T7V5C4N6R1H0ZD.trailcapture";
const TOOLS: [&str; 4] = ["list_captures", "get_capture", "capture_screen", "transfer_capture"];

/// An image with every optional field set: a closed schema must still accept it.
fn full_image() -> Capture {
    model(json!({
        "captureId": IMAGE_ID,
        "kind": "image",
        "name": "Example – iPhone 17 Pro",
        "title": "Example",
        "formatVersion": 1,
        "writerVersion": "0.1.0",
        "deviceId": DEVICE,
        "deviceName": "iPhone 17 Pro",
        "deviceOs": "iOS 27.0",
        "applicationId": "com.example.app",
        "applicationName": "Example",
        "applicationVersion": "1.0",
        "phase": "ready",
        "createdAt": "2027-01-15T08:00:00Z",
        "path": PACKAGE,
        "foldable": true,
        "preview": "QuickLook/Preview.png",
        "thumbnail": "QuickLook/Thumbnail.png",
        "previewLook": "fold3D",
        "image": {
            "file": "screen.png",
            "width": 1206,
            "height": 2622,
            "geometry": full_geometry(),
            "hingeAngleDegrees": 120,
            "view": { "ageMilliseconds": 0, "hingeAngleDegrees": 120, "rotation": [0, 0, 0, 1], "foldTurnShare": 0.5 },
        },
    }))
}

fn full_video() -> Capture {
    let layer_rect = json!({ "x": 0, "y": 0, "width": 872, "height": 1816 });
    model(json!({
        "captureId": VIDEO_ID,
        "kind": "video",
        "name": "Example – iPhone 17 Pro",
        "formatVersion": 1,
        "deviceId": DEVICE,
        "applicationId": "com.example.app",
        "phase": "interrupted",
        "createdAt": "2027-01-15T08:01:00Z",
        "path": "/tmp/does-not-exist/01JBX3M0000000000000000000.trailcapture",
        "foldable": false,
        "preview": "QuickLook/Preview.png",
        "frame": {
            "size": { "width": 872, "height": 1816 },
            "screenRect": { "x": 34, "y": 34, "width": 804, "height": 1748 },
            "cornerRadii": [124, 124, 124, 124],
            "contentRotation": 0,
            "layers": [{
                "role": "shell_underlay",
                "file": "frame/shell-underlay.png",
                "source": layer_rect.clone(),
                "destination": layer_rect,
            }],
        },
        "video": {
            "endedAt": "2027-01-15T08:01:10Z",
            "durationMilliseconds": 10_000,
            "timeline": "video/timeline.jsonl",
            "segments": [{
                "panel": "panel-0",
                "file": "video/panel-0/0001.mp4",
                "width": 1206,
                "height": 2622,
                "codec": "hevc",
                "startMilliseconds": 1,
                "frames": 300,
                "skippedFrames": 0,
                "byteCount": 1_000_000,
            }],
            "sound": {
                "state": "recorded",
                "track": {
                    "file": "video/audio.m4a",
                    "startMilliseconds": 0,
                    "codec": "aac",
                    "sampleRate": 48_000,
                    "channels": 2,
                    "byteCount": 800,
                    "durationMilliseconds": 10_000,
                    "gaps": [{ "startMilliseconds": 600, "durationMilliseconds": 125 }],
                    "gapsTruncated": true,
                },
            },
            "captions": [],
            "interruptions": [
                { "startMilliseconds": 2_000, "durationMilliseconds": 3_200, "code": "runner_unavailable" },
                { "startMilliseconds": 10_000, "code": "device_changed" },
            ],
        },
        "exports": [
            { "exportId": EXPORT_ID, "phase": "rendering", "startedAt": "2027-01-15T08:01:30Z", "progress": 42 },
            {
                "exportId": "00000000-0000-4000-8000-000000000002",
                "phase": "completed",
                "startedAt": "2027-01-15T08:01:20Z",
                "result": {
                    "captureId": VIDEO_ID,
                    "kind": "video",
                    "path": "/tmp/plain.mp4",
                    "width": 1206,
                    "height": 2622,
                    "byteCount": 10,
                    "codec": "h264",
                    "durationMilliseconds": 10_000,
                    "frames": 300,
                    "exportId": "00000000-0000-4000-8000-000000000002",
                },
            },
        ],
    }))
}

#[derive(Default)]
struct Client {
    without_frame: bool,
    reads: Log<CaptureReference>,
    imports: Log<String>,
    exports: Log<(CaptureReference, CaptureExportOptions)>,
    starts: Log<(String, trail_api::CaptureKind)>,
    video: bool,
}

impl Client {
    fn capture(&self) -> Capture {
        let mut capture = if self.video { full_video() } else { full_image() };
        if self.without_frame {
            capture.frame = None;
            capture.foldable = false;
        }
        capture
    }

    fn answer(&self) -> CaptureResult {
        CaptureResult { capture: self.capture(), metadata: model(metadata()), sound_advice: None }
    }
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn read_capture(&self, reference: &CaptureReference) -> TrailClientResult<CaptureResult> {
        self.reads.push(reference.clone());
        Ok(self.answer())
    }

    async fn import_capture(&self, path: &str) -> TrailClientResult<CaptureImportResult> {
        self.imports.push(path.into());
        Ok(CaptureImportResult { capture: self.capture(), imported: false, metadata: model(metadata()) })
    }

    async fn stop_capture(&self, _capture_id: &str) -> TrailClientResult<CaptureResult> {
        Ok(self.answer())
    }

    async fn start_capture(
        &self,
        device_id: &str,
        kind: trail_api::CaptureKind,
        _application_id: Option<&str>,
        _device_sound: Option<bool>,
    ) -> TrailClientResult<CaptureResult> {
        self.starts.push((device_id.into(), kind));
        Ok(self.answer())
    }

    async fn list_captures(
        &self,
        _device_id: Option<&str>,
        _kind: Option<trail_api::CaptureKind>,
    ) -> TrailClientResult<CaptureListResult> {
        Ok(CaptureListResult {
            page_scans: vec![],
            captures: vec![full_image(), full_video()],
            metadata: model(metadata()),
        })
    }

    async fn export_capture(
        &self,
        reference: &CaptureReference,
        options: CaptureExportOptions,
    ) -> TrailClientResult<CaptureExportResult> {
        self.exports.push((reference.clone(), options));
        Ok(CaptureExportResult {
            export: model(json!({
                "captureId": VIDEO_ID,
                "kind": "video",
                "path": "/tmp/does-not-exist/plain.mp4",
                "width": 1206,
                "height": 2622,
                "byteCount": 10,
                "codec": "h264",
                "durationMilliseconds": 10_000,
                "frames": 300,
                "exportId": EXPORT_ID,
            })),
            metadata: model(metadata()),
        })
    }

    async fn devices(&self) -> TrailClientResult<DeviceList> {
        Ok(model(json!({
            "devices": [{
                "deviceId": DEVICE,
                "reference": "11111111",
                "platform": "ios",
                "environment": "simulator",
                "name": "iPhone 17",
                "runtime": "iOS 26",
                "observedState": "started",
                "sessionReadiness": "ready",
                "observedMonotonicNanoseconds": 1,
                "known": false,
            }],
            "diagnostics": [],
            "notConfigured": [],
            "configurationRequired": false,
            "metadata": metadata(),
        })))
    }
}

fn client(video: bool) -> Arc<Client> {
    Arc::new(Client { video, ..Client::default() })
}

async fn call(client: &Arc<Client>, arguments: Value) -> Outcome {
    let mut session = Session::start(client.clone(), Some(DEVICE)).await;
    session.routed(&TOOLS, arguments).await
}

fn links(result: &Outcome) -> Vec<String> {
    result.result["content"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|item| item["type"] == "resource_link")
        .map(|item| item["uri"].as_str().unwrap().to_owned())
        .collect()
}

#[tokio::test]
async fn get_a_capture_reports_export_progress_completed_files_and_missing_audio_without_exporting_again() {
    let client = client(true);
    let result = call(&client, json!({ "action": "show", "captureId": VIDEO_ID })).await;
    assert_eq!(result.output()["captures"], json!([full_video()]));
    let text = result.text();
    assert!(text.contains("125 ms at 600 ms"), "{text}");
    assert!(text.contains("42%"), "{text}");
    assert!(text.contains("/tmp/plain.mp4"), "{text}");
    assert_eq!(client.exports.entries(), []);
}

#[test]
fn a_timeout_can_identify_an_export_without_exposing_paths_or_arbitrary_text() {
    let mut error = TrailClientError::new(TrailClientErrorCode::Internal, "");
    error.details = [
        ("reason", "capture_export_timeout"),
        ("exportId", EXPORT_ID),
        ("path", "/tmp/private.mp4"),
        ("exportId", "/tmp/private.mp4"),
    ]
    .map(|(key, value)| trail_base::TrailErrorDetail::new(key, value))
    .to_vec();

    let details = trail_mcp::result::agent_details(&error).unwrap();
    let expected = [("exportId", EXPORT_ID), ("reason", "capture_export_timeout")];
    assert_eq!(details, expected.map(|(key, value)| (key.to_owned(), value.to_owned())).into_iter().collect());
}

#[tokio::test]
async fn show_and_import_address_a_package_by_path_and_conform() {
    let client = client(false);
    for action in ["show", "import"] {
        call(&client, json!({ "action": action, "path": PACKAGE })).await.output();
    }
    assert_eq!(client.reads.entries(), [CaptureReference::Path(PACKAGE.into())]);
    assert_eq!(client.imports.entries(), [PACKAGE.to_owned()]);

    let ambiguous = json!({ "action": "show", "path": PACKAGE, "captureId": IMAGE_ID });
    assert!(call(&client, ambiguous).await.is_error());
    assert_eq!(client.reads.entries().len(), 1);
}

#[tokio::test]
async fn an_answer_about_one_capture_links_it_as_a_trail_captures_resource() {
    let result = call(&client(false), json!({ "action": "show", "captureId": IMAGE_ID })).await;
    assert_eq!(links(&result), [format!("trail://captures/{IMAGE_ID}")]);
}

#[tokio::test]
async fn the_state_resources_read_the_gallery_and_the_catalog_on_demand() {
    let client = client(false);
    let mut session = Session::start(client.clone(), Some(DEVICE)).await;

    let uri = format!("trail://captures/{IMAGE_ID}");
    let reply = session.request("resources/read", json!({ "uri": uri })).await;
    let content = &reply["result"]["contents"][0];
    assert_eq!(content["mimeType"], "application/json");
    assert!(content["text"].as_str().unwrap().contains(IMAGE_ID));
    assert_eq!(client.reads.entries(), [CaptureReference::Id(IMAGE_ID.into())]);

    let encoded = DEVICE.replace('-', "%2D").replace(':', "%3A");
    let reply = session.request("resources/read", json!({ "uri": format!("trail://devices/{encoded}") })).await;
    assert!(reply["result"]["contents"][0]["text"].as_str().unwrap().contains("iPhone 17"), "{reply}");

    let reply = session.request("resources/read", json!({ "uri": "trail://devices/missing" })).await;
    assert!(!reply["error"].is_null(), "{reply}");

    // A skill file is not a state resource: the skill answers it.
    let reply = session.request("resources/read", json!({ "uri": "skill://trail/SKILL.md" })).await;
    assert_eq!(reply["result"]["contents"][0]["mimeType"], "text/markdown", "{reply}");

    assert_eq!(state_resources::identifier("trail://captures/a/b", state_resources::CAPTURE_PREFIX), None);
    let templates = state_resources::templates();
    let templates: Vec<&str> =
        templates.as_array().unwrap().iter().map(|template| template["uriTemplate"].as_str().unwrap()).collect();
    assert_eq!(templates, ["trail://devices/{deviceId}", "trail://captures/{captureId}"]);
}

#[tokio::test]
async fn a_list_of_fully_populated_images_and_videos_conforms_to_the_closed_output_schema() {
    let result = call(&client(false), json!({ "action": "list" })).await;
    let captures = result.output()["captures"].as_array().unwrap();
    assert_eq!(captures.len(), 2);
    assert!(captures.iter().all(|capture| capture.get("exports").is_none()));
}

#[tokio::test]
async fn an_export_of_a_device_without_a_frame_says_it_left_alone() {
    let mut unframed = Client { video: false, ..Client::default() };
    unframed.without_frame = true;
    let arguments = json!({ "action": "export", "captureId": VIDEO_ID });
    let result = call(&Arc::new(unframed), arguments).await;
    let note = result.output()["notes"][0].as_str().unwrap().to_owned();
    assert!(note.starts_with("Trail has no frame for this device"), "{note}");
}

#[tokio::test]
async fn a_fully_populated_export_carries_the_style_to_the_daemon_and_conforms() {
    let client = client(false);
    let arguments = json!({
        "action": "export",
        "captureId": VIDEO_ID,
        "framed": false,
        "background": "#101010",
        "aspect": "landscape",
        "touches": false,
        "touchColor": "#FF0000",
        "codec": "h264",
        "captions": false,
        "pauses": "keep",
    });
    let result = call(&client, arguments).await;
    assert_eq!(result.output()["export"]["exportId"], EXPORT_ID);
    assert_eq!(
        client.exports.entries(),
        [(
            CaptureReference::Id(VIDEO_ID.into()),
            CaptureExportOptions {
                export_id: None,
                framed: Some(false),
                background: Some("#101010".into()),
                aspect: Some(CaptureAspect::Landscape),
                touches: Some(false),
                touch_color: Some("#FF0000".into()),
                codec: Some(CaptureCodec::H264),
                captions: Some(false),
                pauses: Some(CapturePauses::Keep),
            },
        )]
    );
}

#[tokio::test]
async fn stopping_a_video_that_lost_its_device_says_where_and_why_and_conforms() {
    let result = call(&client(true), json!({ "action": "stop_video", "captureId": VIDEO_ID })).await;
    result.output();
    let text = result.text();
    assert!(text.starts_with(&format!("{VIDEO_ID} ended before it was stopped")), "{text}");
    let interrupted =
        "Interrupted: no picture for 3.2 s at 2.0 s (runner_unavailable); ended early at 10.0 s (device_changed).";
    assert!(text.contains(interrupted), "{text}");
}

#[tokio::test]
async fn an_image_capture_saves_through_the_daemon_and_conforms() {
    let client = client(false);
    call(&client, json!({ "action": "image" })).await.output();
    assert_eq!(client.starts.entries(), [(DEVICE.to_owned(), trail_api::CaptureKind::Image)]);
}
