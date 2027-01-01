//! `trail camera`.

use crate::support;

use async_trait::async_trait;
use support::{Harness, locked, run};
use trail_api as api;
use trail_cli::environment::DaemonEnvironment;
use trail_client::TrailClientResult;
use trail_client_models::TrailErrorDetail;
use trail_client_models::{
    CameraApplyTiming, CameraCapabilityDescription, CameraCodeSymbology, CameraCodesResult, CameraColdBootPolicy,
    CameraDescriptionResult, CameraFrameCode, CameraFrameRect, CameraMutationOperation, CameraMutationResult,
    CameraPreviewFormat, CameraPreviewFrame, CameraPreviewOrigin, CameraPreviewResult, CameraRuntimeSnapshot,
    CameraRuntimeState, CameraSourceFit, CameraSourceKind, CameraSourceSelection, CameraTransactionDisposition,
    CameraTransactionReport, ResponseMetadata, SafeDiagnostic, TrailProtocolVersion,
};

#[derive(Default)]
struct Requests {
    selection: Option<(String, CameraSourceSelection)>,
    preview: Option<(Option<i64>, api::CameraPreviewFormat)>,
}

struct Fake {
    harness: Harness,
    requests: std::sync::Mutex<Requests>,
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

fn fake() -> Fake {
    Fake { harness: Harness::new(), requests: std::sync::Mutex::default() }
}

fn metadata() -> ResponseMetadata {
    ResponseMetadata { protocol_version: TrailProtocolVersion::CURRENT, correlation_id: "corr-camera-cli".to_owned() }
}

fn snapshot(state: CameraRuntimeState) -> CameraRuntimeSnapshot {
    CameraRuntimeSnapshot {
        state,
        has_qr_code: None,
        capture_state: None,
        active_source: None,
        pending_source: None,
        application_id: None,
        process_id: None,
        diagnostic: None,
    }
}

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn describe_camera(&self, device_id: &str) -> TrailClientResult<CameraDescriptionResult> {
        Ok(CameraDescriptionResult {
            device_id: device_id.to_owned(),
            session_id: "session-camera".to_owned(),
            generation: 1,
            description: CameraCapabilityDescription {
                supported_sources: CameraSourceKind::ALL.to_vec(),
                requires_cold_boot: vec![CameraSourceKind::Video, CameraSourceKind::Webcam],
                fit_sources: Vec::new(),
                mirror_sources: Vec::new(),
                cold_boot_policy: CameraColdBootPolicy::UserApprovalRequired,
                cold_boot_hint: Some("-camera-back imagefile:/tmp/trail/source.png".to_owned()),
                applies_on: CameraApplyTiming::NextCameraOpen,
                surfaces: Vec::new(),
                preview_origin: Some(CameraPreviewOrigin::InjectedSource),
                frame: None,
                runtime: snapshot(CameraRuntimeState::Off),
                warnings: Vec::new(),
            },
            metadata: metadata(),
        })
    }

    async fn set_camera_source(
        &self,
        device_id: &str,
        selection: CameraSourceSelection,
    ) -> TrailClientResult<CameraMutationResult> {
        let mut current = snapshot(CameraRuntimeState::Pending);
        current.pending_source = Some(selection.source.clone());
        current.application_id = Some(selection.application_id.clone());
        current.diagnostic = Some(SafeDiagnostic {
            code: "android_camera_cold_boot_required".to_owned(),
            message: "Camera source requires a caller-approved cold boot.".to_owned(),
            fields: vec![TrailErrorDetail::new("requiredFlag", "-camera-back videofile:/tmp/clip.mov")],
        });
        locked(&self.requests).selection = Some((device_id.to_owned(), selection));
        Ok(CameraMutationResult {
            device_id: device_id.to_owned(),
            session_id: "session-camera".to_owned(),
            generation: 1,
            report: CameraTransactionReport {
                operation: CameraMutationOperation::SetSource,
                disposition: CameraTransactionDisposition::Committed,
                previous: snapshot(CameraRuntimeState::Off),
                current,
                failure: None,
                rollback_failure: None,
            },
            metadata: metadata(),
        })
    }

    async fn capture_camera_preview(
        &self,
        device_id: &str,
        max_width: Option<i64>,
        format: api::CameraPreviewFormat,
    ) -> TrailClientResult<CameraPreviewResult> {
        locked(&self.requests).preview = Some((max_width, format));
        Ok(CameraPreviewResult {
            device_id: device_id.to_owned(),
            session_id: "session-camera".to_owned(),
            generation: 2,
            frame: Some(CameraPreviewFrame {
                format: CameraPreviewFormat::Jpeg,
                data: vec![9, 8, 7],
                width: 320,
                height: 240,
                origin: CameraPreviewOrigin::DeviceFrame,
                safe_area: CameraFrameRect { x: 0, y: 0, width: 320, height: 240 },
            }),
            metadata: metadata(),
        })
    }

    async fn read_camera_codes(&self, device_id: &str) -> TrailClientResult<CameraCodesResult> {
        Ok(CameraCodesResult {
            device_id: device_id.to_owned(),
            session_id: "session-camera".to_owned(),
            generation: 2,
            codes: Some(vec![CameraFrameCode::new("line\nnext", CameraCodeSymbology::Qr)?]),
            metadata: metadata(),
        })
    }
}

#[tokio::test]
async fn set_parses_the_options_and_forwards_the_selected_device() {
    let fake = fake();
    let arguments = [
        "camera",
        "set",
        "--device",
        "ios:camera",
        "--kind",
        "video",
        "--path",
        "/tmp/clip.mov",
        "--app",
        "com.example.app",
        "--fit",
        "cover",
    ];
    assert_eq!(run(&fake, &arguments).await, 0);

    let requests = locked(&fake.requests);
    let (device, selection) = requests.selection.as_ref().unwrap();
    assert_eq!(device, "ios:camera");
    assert_eq!(selection.application_id, "com.example.app");
    assert_eq!(selection.source.kind, CameraSourceKind::Video);
    assert_eq!(selection.source.path.as_deref(), Some("/tmp/clip.mov"));
    assert_eq!(selection.source.fit, CameraSourceFit::Cover);
    let output = fake.harness.output();
    assert!(output.contains("Camera source set for ios:camera"));
    assert!(output.contains("required-flag=-camera-back videofile:/tmp/clip.mov"));
}

#[tokio::test]
async fn generated_source_passes_qr_only_to_the_selected_app() {
    let fake = fake();
    let args =
        ["camera", "set", "--device", "ios:camera", "--app", "com.example.app", "--kind", "red", "--qr", "sample-code"];
    assert_eq!(run(&fake, &args).await, 0);
    let requests = locked(&fake.requests);
    let (_, selection) = requests.selection.as_ref().unwrap();
    assert_eq!(selection.source.kind, CameraSourceKind::Red);
    assert_eq!(selection.qr.as_deref(), Some("sample-code"));
    assert!(!fake.harness.output().contains("sample-code"));
}

async fn mirrored(kind: &str, extra: &[&str]) -> bool {
    let fake = fake();
    let mut arguments = vec!["camera", "set", "--device", "ios:camera", "--kind", kind, "--app", "com.example.app"];
    if kind != "webcam" {
        arguments.extend(["--path", "/tmp/a.png"]);
    }
    arguments.extend(extra);
    assert_eq!(run(&fake, &arguments).await, 0);
    locked(&fake.requests).selection.as_ref().unwrap().1.source.mirror
}

#[tokio::test]
async fn set_mirrors_a_webcam_by_default_and_honors_the_flags() {
    assert!(mirrored("webcam", &[]).await);
    assert!(!mirrored("webcam", &["--no-mirror"]).await);
    assert!(!mirrored("image", &[]).await);
    assert!(mirrored("image", &["--mirror"]).await);
}

#[tokio::test]
async fn describe_prints_the_timing_cold_boot_sources_and_hint() {
    let fake = fake();
    assert_eq!(run(&fake, &["camera", "describe", "--device", "ios:camera"]).await, 0);
    let output = fake.harness.output();
    assert!(output.contains("applies-on=next-camera-open"));
    assert!(output.contains("requires-cold-boot=[video,webcam]"));
    assert!(output.contains("cold-boot-hint=-camera-back imagefile:"));
}

#[tokio::test]
async fn preview_writes_the_bytes_to_the_named_file() {
    let fake = fake();
    let arguments = [
        "camera",
        "preview",
        "frame.jpg",
        "--device",
        "ios:camera",
        "--format",
        "jpeg",
        "--max-width",
        "320",
        "--force",
    ];
    assert_eq!(run(&fake, &arguments).await, 0);

    let files = locked(&fake.harness.files);
    let (destination, data, overwrite) = &files[0];
    assert_eq!(data, &[9, 8, 7]);
    assert_eq!(destination.file_name().and_then(|name| name.to_str()), Some("frame.jpg"));
    assert!(overwrite);
    assert_eq!(locked(&fake.requests).preview, Some((Some(320), api::CameraPreviewFormat::Jpeg)));
}

#[tokio::test]
async fn codes_escape_control_characters_for_the_terminal() {
    let fake = fake();
    assert_eq!(run(&fake, &["camera", "codes", "--device", "ios:camera"]).await, 0);
    let output = fake.harness.output();
    assert!(output.contains("line\\nnext"));
    assert!(!output.contains("line\nnext"));
}
