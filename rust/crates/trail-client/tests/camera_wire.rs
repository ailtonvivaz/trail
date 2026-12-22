//! What the client sends for each camera operation and how it reads the answer.

mod support;

use serde_json::{Value, json};
use support::{FakeDaemon, Raw, metadata};
use trail_api::{ClientKind, ProtocolVersion};
use trail_client::TrailClient;
use trail_client_models::{
    CameraApplyTiming, CameraColdBootPolicy, CameraFrameGeometrySource, CameraFrameRect, CameraMutationOperation,
    CameraPreviewFormat, CameraPreviewOrigin, CameraRuntimeState, CameraSource, CameraSourceFit, CameraSourceKind,
    CameraSourceSelection, CameraTransactionDisposition,
};

const DEVICE: &str = "ios-simulator:11111111-2222-3333-4444-555555555555";
const ANDROID: &str = "android-emulator:Pixel_9_API_36";
const APPLICATION: &str = "com.example.Sample";

fn description(android: bool) -> Value {
    let all = json!(["image", "video", "webcam"]);
    let description = if android {
        json!({
            "supportedSources": all,
            "requiresColdBoot": ["video", "webcam"],
            "fitSources": ["image", "video"],
            "mirrorSources": [],
            "coldBootPolicy": "user-approval-required",
            "coldBootHint": "-camera-back imagefile:/tmp/trail/source.png",
            "appliesOn": "next-camera-open",
            "surfaces": [{ "id": "preview", "supported": true }],
            "previewOrigin": "injected-source",
            "frame": {
                "width": 640, "height": 480,
                "safeArea": { "x": 0, "y": 0, "width": 360, "height": 480 },
                "source": "platform-dictated",
            },
            "runtime": { "state": "off" },
            "warnings": [],
        })
    } else {
        json!({
            "supportedSources": all,
            "requiresColdBoot": [],
            "coldBootPolicy": "unsupported",
            "appliesOn": "immediate",
            "surfaces": [
                { "id": "preview", "supported": true },
                { "id": "picker", "supported": false, "note": "Outside the current surface." },
            ],
            "previewOrigin": "device-frame",
            "frame": {
                "width": 1080, "height": 1440,
                "safeArea": { "x": 210, "y": 0, "width": 660, "height": 1440 },
                "source": "trail-canonical",
            },
            "runtime": { "state": "off" },
            "warnings": [],
        })
    };
    description
}

fn mutation(device_id: &str, android: bool) -> Value {
    let mut current = json!({
        "state": "pending",
        "pendingSource": { "kind": "video", "path": "/tmp/clip.mov", "fit": "cover" },
        "applicationId": APPLICATION,
    });
    if android {
        current["diagnostic"] = json!({
            "code": "android_camera_cold_boot_required",
            "message": "Camera source requires a caller-approved cold boot.",
            "fields": [{ "key": "requiredFlag", "value": "-camera-back videofile:/tmp/clip.mov" }],
        });
    }
    json!({
        "deviceId": device_id,
        "sessionId": "session-camera",
        "generation": 7,
        "report": {
            "operation": "set_source",
            "disposition": "committed",
            "previous": { "state": "off" },
            "current": current,
        },
        "metadata": metadata(),
    })
}

/// A daemon that answers each camera route for `device_id`.
async fn camera_daemon(device_id: &'static str, android: bool) -> FakeDaemon {
    FakeDaemon::start_raw(move |path, _| {
        if path.contains("preview") {
            let (width, height, safe_y, safe_width, safe_height, origin) = if android {
                ("640", "480", "0", "360", "480", "injected-source")
            } else {
                ("320", "240", "10", "320", "220", "device-frame")
            };
            let mut answer = Raw { status: 200, headers: Vec::new(), body: vec![1, 2, 3] };
            answer.headers = [
                ("Content-Type", "image/png"),
                ("Cache-Control", "no-store"),
                ("X-Trail-Correlation-ID", "corr-camera-preview"),
                ("X-Trail-Device-ID", device_id),
                ("X-Trail-Session-ID", "session-camera"),
                ("X-Trail-Session-Generation", "8"),
                ("X-Trail-Camera-Preview-Origin", origin),
                ("X-Trail-Pixel-Width", width),
                ("X-Trail-Pixel-Height", height),
                ("X-Trail-Safe-Area-X", "0"),
                ("X-Trail-Safe-Area-Y", safe_y),
                ("X-Trail-Safe-Area-Width", safe_width),
                ("X-Trail-Safe-Area-Height", safe_height),
            ]
            .into_iter()
            .map(|(name, value)| (name, value.to_owned()))
            .collect();
            return Some(answer);
        }
        let answer = if path.contains("code") {
            json!({ "deviceId": device_id, "sessionId": "session-camera", "generation": 8, "metadata": metadata() })
        } else if path.contains("source") {
            mutation(device_id, android)
        } else {
            json!({
                "deviceId": device_id, "sessionId": "session-camera", "generation": 7,
                "description": description(android), "metadata": metadata(),
            })
        };
        Some(Raw::json(200, &answer))
    })
    .await
}

fn camera_client(daemon: &FakeDaemon, kind: ClientKind, instance: &str) -> TrailClient {
    let (mut client, _) = daemon.client();
    client.client_kind = kind;
    client.client_instance_id = instance.to_owned();
    client
}

fn video(path: &str, fit: CameraSourceFit, mirror: Option<bool>) -> CameraSourceSelection {
    let source = CameraSource::new(CameraSourceKind::Video, Some(path.to_owned()), None, fit, mirror).unwrap();
    CameraSourceSelection::new(source, APPLICATION).unwrap()
}

fn assert_current_protocol(daemon: &FakeDaemon) {
    let version = ProtocolVersion::CURRENT.to_string();
    assert_eq!(daemon.requests()[0].header("X-Trail-Protocol-Version"), Some(version.as_str()));
}

#[tokio::test]
async fn a_device_selector_resolves_to_the_canonical_camera_response_identity() {
    let daemon = camera_daemon(DEVICE, false).await;
    let client = camera_client(&daemon, ClientKind::Test, "test-camera-selector");

    let result = client.describe_camera("@started").await.unwrap();

    assert_eq!(result.device_id, DEVICE);
}

#[tokio::test]
async fn describe_maps_surface_coverage_and_canonical_frame_geometry() {
    let daemon = camera_daemon(DEVICE, false).await;
    let client = camera_client(&daemon, ClientKind::Cli, "cli-camera-describe");

    let described = client.describe_camera(DEVICE).await.unwrap().description;

    let surfaces: Vec<(&str, bool)> =
        described.surfaces.iter().map(|surface| (surface.id.as_str(), surface.supported)).collect();
    assert_eq!(surfaces, [("preview", true), ("picker", false)]);
    assert_eq!(described.preview_origin, Some(CameraPreviewOrigin::DeviceFrame));
    let frame = described.frame.unwrap();
    assert_eq!((frame.width, frame.height), (1080, 1440));
    assert_eq!(frame.safe_area, Some(CameraFrameRect { x: 210, y: 0, width: 660, height: 1440 }));
    assert_eq!(frame.source, CameraFrameGeometrySource::TrailCanonical);
    let all = [CameraSourceKind::Image, CameraSourceKind::Video, CameraSourceKind::Webcam];
    // A daemon that sends no fitSources or mirrorSources applies both to every supported source.
    assert_eq!(described.fit_sources, all);
    assert_eq!(described.mirror_sources, all);
}

#[tokio::test]
async fn set_maps_protocol_identity_application_source_and_transaction() {
    let daemon = camera_daemon(DEVICE, false).await;
    let client = camera_client(&daemon, ClientKind::Cli, "cli-camera-01");

    let selection = video("/tmp/clip.mov", CameraSourceFit::Cover, Some(true));
    let result = client.set_camera_source(DEVICE, &selection).await.unwrap();

    assert_current_protocol(&daemon);
    let body = daemon.last_body();
    assert_eq!(body["deviceId"], DEVICE);
    assert_eq!(body["clientKind"], "cli");
    assert_eq!(body["clientInstanceId"], "cli-camera-01");
    assert_eq!(body["applicationId"], APPLICATION);
    assert_eq!(body["source"], json!({ "kind": "video", "path": "/tmp/clip.mov", "fit": "cover", "mirror": true }));
    assert_eq!(result.device_id, DEVICE);
    assert_eq!(result.report.operation, CameraMutationOperation::SetSource);
    assert_eq!(result.report.disposition, CameraTransactionDisposition::Committed);
    assert_eq!(result.report.current.pending_source.map(|source| source.kind), Some(CameraSourceKind::Video));
}

#[tokio::test]
async fn preview_maps_the_bounded_request_and_the_raw_image_metadata() {
    let daemon = camera_daemon(DEVICE, false).await;
    let client = camera_client(&daemon, ClientKind::Cli, "cli-camera-preview");

    let result = client.capture_camera_preview(DEVICE, Some(320), CameraPreviewFormat::Png).await.unwrap();

    assert_current_protocol(&daemon);
    let body = daemon.last_body();
    assert_eq!(body["deviceId"], DEVICE);
    assert_eq!(body["maxWidth"], 320);
    assert_eq!(body["format"], "png");
    let frame = result.frame.unwrap();
    assert_eq!(frame.data, [1, 2, 3]);
    assert_eq!((frame.width, frame.height), (320, 240));
    assert_eq!(frame.safe_area, CameraFrameRect { x: 0, y: 10, width: 320, height: 220 });
}

#[tokio::test]
async fn android_describe_pending_mutation_and_preview_keep_the_contract() {
    let daemon = camera_daemon(ANDROID, true).await;
    let client = camera_client(&daemon, ClientKind::Test, "test-camera-android");

    let described = client.describe_camera(ANDROID).await.unwrap().description;

    assert_eq!(described.requires_cold_boot, [CameraSourceKind::Video, CameraSourceKind::Webcam]);
    assert_eq!(described.fit_sources, [CameraSourceKind::Image, CameraSourceKind::Video]);
    assert!(described.mirror_sources.is_empty());
    assert_eq!(described.cold_boot_policy, CameraColdBootPolicy::UserApprovalRequired);
    assert_eq!(described.cold_boot_hint.as_deref(), Some("-camera-back imagefile:/tmp/trail/source.png"));
    assert_eq!(described.applies_on, CameraApplyTiming::NextCameraOpen);
    assert_eq!(described.preview_origin, Some(CameraPreviewOrigin::InjectedSource));
    assert_eq!(described.frame.map(|frame| frame.source), Some(CameraFrameGeometrySource::PlatformDictated));

    let selection = video("/tmp/clip.mov", CameraSourceFit::Contain, None);
    let configured = client.set_camera_source(ANDROID, &selection).await.unwrap();
    assert_eq!(configured.report.current.state, CameraRuntimeState::Pending);
    let diagnostic = configured.report.current.diagnostic.unwrap();
    let flag = diagnostic.fields.iter().find(|field| field.key == "requiredFlag").map(|field| field.value.as_str());
    assert_eq!(flag, Some("-camera-back videofile:/tmp/clip.mov"));

    let preview = client.capture_camera_preview(ANDROID, None, CameraPreviewFormat::Jpeg).await.unwrap();
    let frame = preview.frame.unwrap();
    assert_eq!(frame.origin, CameraPreviewOrigin::InjectedSource);
    assert_eq!((frame.width, frame.height), (640, 480));
    assert_eq!(frame.safe_area, CameraFrameRect { x: 0, y: 0, width: 360, height: 480 });
}

#[tokio::test]
async fn a_code_read_keeps_no_frame_distinct_from_an_empty_detection() {
    let daemon = camera_daemon(DEVICE, false).await;
    let client = camera_client(&daemon, ClientKind::Cli, "cli-camera-codes");

    let result = client.read_camera_codes(DEVICE).await.unwrap();

    assert_eq!(result.codes, None);
    assert_eq!(
        serde_json::to_value(result.metadata.protocol_version).unwrap(),
        serde_json::to_value(ProtocolVersion::CURRENT).unwrap()
    );
}
