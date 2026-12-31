//! `trail screen`, `trail snapshot`, `trail capture` and the daemon notice every result carries.

use crate::support;

use std::path::{Path, PathBuf};

use async_trait::async_trait;
use serde_json::{Value, json};
use support::{Harness, locked, parsed, run};
use trail_api as api;
use trail_cli::environment::DaemonEnvironment;
use trail_client::installation::Notice;
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::{
    Capture, CaptureAudioGap, CaptureAudioTrack, CaptureExport, CaptureExportOptions, CaptureExportResult,
    CaptureExportStatus, CaptureExportStatusPhase, CaptureKind, CaptureListResult, CapturePhase, CaptureReference,
    CaptureResult, CaptureVideo, CaptureVideoSound, DaemonShutdownResult, DeviceList, PerceptionElement,
    PerceptionProjection, PerceptionQuality, PerceptionRole, PerceptionSnapshot, ProtectedScreen,
    ProtectedScreenCredential, ProtectedScreenKind, ProtectedScreenResult, ResponseMetadata, ScreenCapture,
    ScreenGeometry, ScreenInfo, ScreenOrientation, ScreenPixelSize, ScreenRect, Timestamp, TrailProtocolVersion,
};

const EXPORT_ID: &str = "00000000-0000-4000-8000-000000000001";
const CAPTURE_ID: &str = "01JBX3M0000000000000000000";

fn unexpected() -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::Internal, "Unexpected output-command test operation.")
}

fn metadata() -> ResponseMetadata {
    ResponseMetadata {
        protocol_version: TrailProtocolVersion::CURRENT,
        correlation_id: "correlation-output".to_owned(),
    }
}

fn geometry() -> ScreenGeometry {
    ScreenGeometry {
        viewport_in_screen_points: ScreenRect { x: 0.0, y: 0.0, width: 390.0, height: 844.0 },
        pixel_size: Some(ScreenPixelSize { width: 1_170, height: 2_532 }),
        scale: 3.0,
        orientation: ScreenOrientation::Portrait,
        device_physical_orientation: None,
        display: None,
        corner_radii: None,
    }
}

fn screenshot(png: Vec<u8>) -> ScreenCapture {
    ScreenCapture {
        device_id: "ios:explicit".to_owned(),
        png,
        geometry: geometry(),
        sha256: "a".repeat(64),
        session_id: "session-output".to_owned(),
        generation: 2,
        captured_at_monotonic_nanoseconds: 51,
        metadata: metadata(),
    }
}

fn element(index: i64, role: PerceptionRole, label: &str, identifier: Option<&str>) -> PerceptionElement {
    PerceptionElement {
        element_id: format!("node-{index}"),
        stable_id: format!("stable-{}", (index + 1).to_string().repeat(64)),
        parent_element_id: (index > 0).then(|| "node-0".to_owned()),
        index,
        depth: index,
        role,
        platform_role: "XCUIElementTypeOther".to_owned(),
        accessibility_identifier: identifier.map(str::to_owned),
        label: Some(label.to_owned()),
        title: None,
        value: None,
        placeholder: None,
        frame_in_screen_points: ScreenRect { x: 20.0, y: 700.0, width: 350.0, height: 44.0 },
        enabled: true,
        focused: None,
        selected: None,
        heading: None,
        checkable: None,
        checked: None,
        system_owner: None,
        scrollable: None,
        can_scroll_forward: None,
        can_scroll_backward: None,
        clipped_fields: None,
        offscreen: None,
        covered_by: None,
    }
}

fn snapshot() -> PerceptionSnapshot {
    PerceptionSnapshot {
        snapshot_id: "snapshot-test".to_owned(),
        projection: PerceptionProjection::Canonical,
        device_id: "ios:explicit".to_owned(),
        application_id: "app.example".to_owned(),
        geometry: geometry(),
        quality: PerceptionQuality::Complete,
        truncated: false,
        truncation_reason: None,
        external_control_hint: None,
        omitted_element_count: 0,
        keyboard_visible: None,
        readiness: None,
        elements: vec![
            element(0, PerceptionRole::Application, "Example", None),
            element(1, PerceptionRole::Button, "Continue", Some("continue-button")),
        ],
        offscreen: None,
        presence: None,
        screen_reader: None,
        session_id: "session-output".to_owned(),
        generation: 2,
        mutation_sequence: 1,
        captured_at_monotonic_nanoseconds: 52,
        semantic_fingerprint: "3".repeat(64),
        metadata: metadata(),
    }
}

fn capture() -> Capture {
    let at = |seconds| Timestamp::from_unix_seconds(seconds).unwrap();
    Capture {
        capture_id: CAPTURE_ID.to_owned(),
        kind: CaptureKind::Video,
        name: "Example".to_owned(),
        title: None,
        format_version: 1,
        writer_version: None,
        device_id: None,
        device_name: None,
        device_os: None,
        application_id: None,
        application_name: None,
        application_version: None,
        phase: CapturePhase::Ready,
        created_at: at(100),
        path: "/tmp/example.trailcapture".to_owned(),
        foldable: false,
        hardware_model: None,
        preview: None,
        thumbnail: None,
        preview_look: None,
        frame: None,
        image: None,
        video: Some(CaptureVideo {
            ended_at: Some(at(102)),
            duration_milliseconds: Some(2_000),
            timeline: "video/timeline.jsonl".to_owned(),
            segments: Vec::new(),
            sound: CaptureVideoSound::Recorded {
                track: CaptureAudioTrack {
                    file: "video/audio.m4a".to_owned(),
                    start_milliseconds: 0,
                    codec: "aac".to_owned(),
                    sample_rate: 48_000,
                    channels: 2,
                    byte_count: 800,
                    duration_milliseconds: 2_000,
                    gaps: Some(vec![CaptureAudioGap { start_milliseconds: 600, duration_milliseconds: 125 }]),
                    gaps_truncated: None,
                },
            },
            captions: Vec::new(),
            interruptions: None,
            still_stretches: None,
        }),
        exports: Some(vec![CaptureExportStatus {
            export_id: EXPORT_ID.to_owned(),
            phase: CaptureExportStatusPhase::Rendering,
            started_at: at(105),
            progress: Some(42),
            result: None,
        }]),
    }
}

struct Fake {
    harness: Harness,
    screenshot: ScreenCapture,
    capture: Option<Capture>,
    export: Option<CaptureExport>,
}

impl Fake {
    fn new() -> Self {
        Self {
            harness: Harness::new(),
            screenshot: screenshot(b"private-png-payload".to_vec()),
            capture: None,
            export: None,
        }
    }
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn devices(&self) -> TrailClientResult<DeviceList> {
        Err(unexpected())
    }

    async fn shutdown_daemon(&self) -> TrailClientResult<Option<DaemonShutdownResult>> {
        Err(unexpected())
    }

    async fn screen_info(&self, device_id: &str) -> TrailClientResult<ScreenInfo> {
        self.harness.record(format!("screenInfo:{device_id}"));
        Ok(ScreenInfo {
            device_id: "ios:explicit".to_owned(),
            geometry: geometry(),
            session_id: "session-output".to_owned(),
            generation: 2,
            captured_at_monotonic_nanoseconds: 50,
            metadata: metadata(),
        })
    }

    async fn protected_screen(&self, device_id: &str) -> TrailClientResult<ProtectedScreenResult> {
        self.harness.record(format!("protectedScreen:{device_id}"));
        Ok(ProtectedScreenResult {
            device_id: device_id.to_owned(),
            session_id: "session-1".to_owned(),
            generation: 1,
            protected_screen: Some(ProtectedScreen {
                kind: ProtectedScreenKind::LockScreen,
                credential: Some(ProtectedScreenCredential::Pin),
                package_name: None,
                keyboard_shown: false,
            }),
            capture_shows_protected_screens: false,
            metadata: metadata(),
        })
    }

    async fn full_page_screenshot(
        &self,
        device_id: &str,
        request: trail_client_models::ScrollRequest,
    ) -> TrailClientResult<trail_client_models::FullPageScreenshot> {
        self.harness.record(format!("fullPage:{device_id}:{}:{}", request.max_swipes, request.timeout_milliseconds));
        Ok(trail_client_models::FullPageScreenshot {
            png: self.screenshot.png.clone(),
            pages: 3,
            stop: "maxPages".into(),
            viewport_height: 400,
            fixed_top_height: Some(40),
            fixed_bottom_height: None,
        })
    }

    async fn capture_screen_image(&self, device_id: &str) -> TrailClientResult<ScreenCapture> {
        self.harness.record(format!("captureScreenImage:{device_id}"));
        Ok(self.screenshot.clone())
    }

    async fn capture_perception_snapshot(
        &self,
        device_id: &str,
        application_id: Option<&str>,
    ) -> TrailClientResult<PerceptionSnapshot> {
        let application = application_id.unwrap_or("focus");
        self.harness.record(format!("capturePerceptionSnapshot:{device_id}:{application}"));
        Ok(snapshot())
    }

    async fn capture_agent_perception_snapshot(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        _layers: &[api::PerceptionLayer],
    ) -> TrailClientResult<PerceptionSnapshot> {
        let application = application_id.unwrap_or("focus");
        self.harness.record(format!("captureAgentPerceptionSnapshot:{device_id}:{application}"));
        Ok(snapshot())
    }

    async fn list_captures(
        &self,
        _device_id: Option<&str>,
        _kind: Option<api::CaptureKind>,
    ) -> TrailClientResult<CaptureListResult> {
        let capture = self.capture.clone().ok_or_else(unexpected)?;
        Ok(CaptureListResult { page_scans: vec![], captures: vec![capture], metadata: metadata() })
    }

    async fn read_capture(&self, _capture: &CaptureReference) -> TrailClientResult<CaptureResult> {
        let capture = self.capture.clone().ok_or_else(unexpected)?;
        Ok(CaptureResult { capture, metadata: metadata(), sound_advice: None })
    }

    async fn export_capture(
        &self,
        _capture: &CaptureReference,
        _options: CaptureExportOptions,
    ) -> TrailClientResult<CaptureExportResult> {
        self.harness.record("exportCapture");
        let export = self.export.clone().ok_or_else(unexpected)?;
        Ok(CaptureExportResult { export, metadata: metadata() })
    }
}

#[tokio::test]
async fn two_tasks_in_one_directory_keep_their_defaults_across_fresh_invocations() {
    let mut fake = Fake::new();
    for (task, variable, arguments) in [
        ("first", None, vec!["screen"]),
        ("second", Some("B"), vec!["screen"]),
        ("first", None, vec!["screen", "--device", "B"]),
        ("first", None, vec!["screen"]),
    ] {
        *locked(&fake.harness.client_instance_id) = Some(task.to_owned());
        fake.harness.variables.clear();
        if let Some(device) = variable {
            fake.harness.variables.insert("TRAIL_DEVICE".to_owned(), device.to_owned());
        }
        assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    }
    fake.harness.variables.insert("TRAIL_SESSION_ID".to_owned(), "two tasks".to_owned());
    assert_ne!(run(&fake, &["screen"]).await, 0);
    assert_eq!(
        fake.harness.calls(),
        [
            "screenInfo:@session:first:@started",
            "screenInfo:@session:second:B",
            "screenInfo:B",
            "screenInfo:@session:first:@started",
        ]
    );
}

#[tokio::test]
async fn screen_uses_shared_device_precedence_and_emits_the_stable_json_envelope() {
    let mut fake = Fake::new();
    fake.harness.variables.insert("TRAIL_DEVICE".to_owned(), "ios:environment".to_owned());
    assert_eq!(run(&fake, &["screen", "--device", "ios:explicit", "--json"]).await, 0);
    assert_eq!(fake.harness.calls(), ["screenInfo:ios:explicit"]);
    let envelope = fake.harness.json();
    assert_eq!(envelope["command"], json!("screen"));
    assert_eq!(envelope["status"], json!("success"));
    // Brief by default, not the whole geometry.
    let mut keys: Vec<&String> = envelope["data"].as_object().unwrap().keys().collect();
    keys.sort();
    assert_eq!(keys, ["orientation", "scale", "viewport"]);
    assert_eq!(envelope["data"]["orientation"], json!("portrait"));
    assert_eq!(fake.harness.errors(), "");
}

#[tokio::test]
async fn screen_info_text_is_three_lines() {
    let fake = Fake::new();
    assert_eq!(run(&fake, &["screen", "info", "--device", "ios:explicit"]).await, 0);
    let output = fake.harness.output();
    let lines: Vec<&str> = output.lines().collect();
    assert_eq!(lines.len(), 3, "{output}");
    assert!(lines[0].starts_with("Viewport: ") && lines[0].ends_with(" pt"), "{output}");
    assert!(lines[1].starts_with("Scale: "), "{output}");
    assert_eq!(lines[2], "Orientation: portrait");
}

#[tokio::test]
async fn a_daemon_coexistence_notice_warns_once_on_stderr_and_rides_the_json_envelope() {
    let fake = Fake::new();
    *locked(&fake.harness.notice) = Some(Notice::NewerDaemon);
    let arguments = ["screen", "--device", "ios:a", "--json"];
    assert_eq!(run(&fake, &arguments).await, 0);
    assert_eq!(fake.harness.json()["notice"], json!("newer_daemon"));
    let warning = fake.harness.errors();
    assert!(warning.starts_with("warning [newer_daemon]: A newer Trail daemon is running"), "{warning}");
    assert_eq!(warning.lines().count(), 1);

    // The notice is handed out once: the next result carries none.
    assert_eq!(run(&fake, &arguments).await, 0);
    let output = fake.harness.output();
    let second: Value = serde_json::from_str(output.lines().last().unwrap()).unwrap();
    assert_eq!(second.get("notice"), None);
    assert_eq!(fake.harness.errors().lines().count(), 1);
}

#[tokio::test]
async fn a_failed_command_still_carries_the_daemon_notice_in_the_json_failure_envelope() {
    let fake = Fake::new();
    *locked(&fake.harness.notice) = Some(Notice::NewerDaemon);
    assert_ne!(run(&fake, &["daemon", "stop", "--json"]).await, 0);
    let envelope = fake.harness.json();
    assert_eq!(envelope["status"], json!("error"));
    assert_eq!(envelope["notice"], json!("newer_daemon"));
    assert!(fake.harness.errors().contains("warning [newer_daemon]"), "{}", fake.harness.errors());
}

#[tokio::test]
async fn a_notice_also_warns_in_human_output_and_leaves_stdout_alone() {
    let fake = Fake::new();
    *locked(&fake.harness.notice) = Some(Notice::SameVersionOtherBuild);
    assert_eq!(run(&fake, &["screen", "--device", "ios:a"]).await, 0);
    let errors = fake.harness.errors();
    assert!(errors.starts_with("warning [same_version_other_build]:"), "{errors}");
    assert!(!fake.harness.output().contains("warning"));
}

#[tokio::test]
async fn screen_protected_reads_the_protected_screen_as_json_and_as_one_human_line() {
    let fake = Fake::new();
    let arguments = ["screen", "protected", "--device", "android:explicit", "--json"];
    assert_eq!(run(&fake, &arguments).await, 0);
    assert_eq!(fake.harness.calls(), ["protectedScreen:android:explicit"]);
    let envelope = fake.harness.json();
    assert_eq!(envelope["command"], json!("screen.protected"));
    assert_eq!(envelope["data"]["protectedScreen"]["kind"], json!("lockScreen"));
    assert_eq!(envelope["data"]["protectedScreen"]["credential"], json!("pin"));

    let human = Fake::new();
    assert_eq!(run(&human, &["screen", "protected", "--device", "android:explicit"]).await, 0);
    let output = human.harness.output();
    assert!(output.contains("Protected: Lock screen PIN entry."), "{output}");
}

#[tokio::test]
async fn full_page_writes_a_partial_png_and_reports_its_limit() {
    let fake = Fake::new();
    let args = [
        "screen",
        "image",
        "page.png",
        "--full-page",
        "--device",
        "ios:explicit",
        "--max-pages",
        "3",
        "--timeout-ms",
        "12000",
        "--json",
    ];
    assert_eq!(run(&fake, &args).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), ["fullPage:ios:explicit:3:12000"]);
    let files = locked(&fake.harness.files);
    assert_eq!(files.len(), 1);
    assert_eq!(files[0].1, fake.screenshot.png);
    let envelope = fake.harness.json();
    assert_eq!(envelope["command"], "screen.image");
    let data = &envelope["data"];
    assert_eq!(data["pages"], 3);
    assert_eq!(data["stop"], "maxPages");
    assert_eq!(data["reachedEnd"], false);
    assert_eq!(data["viewportHeight"], 400);
    assert_eq!(data["fixedTopHeight"], 40);
    assert_eq!(data.get("fixedBottomHeight"), None);
    assert_eq!(data.get("positionRestored"), None);
    assert_eq!(data.get("png"), None);
}

#[tokio::test]
async fn full_page_uses_the_capture_defaults_only_when_requested() {
    let fake = Fake::new();
    let args = ["screen", "image", "page.png", "--full-page", "--device", "ios:explicit"];
    assert_eq!(run(&fake, &args).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), ["fullPage:ios:explicit:10:30000"]);
}

#[tokio::test]
async fn full_page_rejects_mixed_modes_before_contacting_the_device() {
    for options in [
        &["--app", "com.example.app"][..],
        &["--within-id", "list"],
        &["--max-pages", "10"],
        &["--timeout-ms", "30000"],
        &["--full-page", "--vision", "blurred"],
        &["--full-page", "--level", "2"],
        &["--full-page", "--resolution", "default"],
    ] {
        let fake = Fake::new();
        let mut args = vec!["screen", "image", "page.png", "--device", "ios:explicit", "--json"];
        args.extend_from_slice(options);
        assert_ne!(run(&fake, &args).await, 0, "{args:?}");
        assert!(fake.harness.calls().is_empty());
        assert!(locked(&fake.harness.files).is_empty());
        let envelope = fake.harness.json();
        assert_eq!(envelope["command"], "screen.image");
        assert_eq!(envelope["status"], "error");
        assert!(envelope["error"]["message"].as_str().unwrap().contains("--full-page"));
    }
}

#[tokio::test]
async fn full_page_rejects_invalid_limits_and_non_png_paths_before_scrolling() {
    for (name, pages, ms) in
        [("page.png", "0", "1"), ("page.png", "51", "1"), ("page.png", "1", "60001"), ("page.jpg", "1", "1")]
    {
        let fake = Fake::new();
        let args = [
            "screen",
            "image",
            name,
            "--full-page",
            "--device",
            "ios:explicit",
            "--max-pages",
            pages,
            "--timeout-ms",
            ms,
        ];
        assert_ne!(run(&fake, &args).await, 0);
        assert_eq!(fake.harness.calls(), Vec::<String>::new());
    }
}

#[tokio::test]
async fn screenshot_keeps_the_png_out_of_json_and_passes_the_absolute_path_and_force_to_persistence() {
    let mut fake = Fake::new();
    fake.harness.current_directory = PathBuf::from("/tmp/trail-cli-output");
    let arguments =
        ["screen", "image", "capture.png", "--device", "ios:explicit", "--force", "--json", "--resolution", "native"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), ["captureScreenImage:ios:explicit"]);
    let written = locked(&fake.harness.files).clone();
    assert_eq!(written, [(PathBuf::from("/tmp/trail-cli-output/capture.png"), b"private-png-payload".to_vec(), true)]);
    let data = fake.harness.json()["data"].clone();
    let destination: PathBuf = Path::new("/tmp/trail-cli-output/capture.png").components().collect();
    assert_eq!(data["outputPath"], json!(destination.display().to_string()));
    assert_eq!(data["byteCount"], json!(fake.screenshot.png.len()));
    assert_eq!(data["sha256"], json!(fake.screenshot.sha256));
    assert_eq!(data.get("png"), None);
    assert!(!fake.harness.output().contains("private-png-payload"));
}

#[tokio::test]
async fn snapshot_text_is_the_compact_agent_view_one_line_per_element() {
    let fake = Fake::new();
    assert_eq!(run(&fake, &["snapshot", "--app", "app.example", "--device", "ios:explicit"]).await, 0);
    assert_eq!(fake.harness.calls(), ["captureAgentPerceptionSnapshot:ios:explicit:app.example"]);
    let output = fake.harness.output();
    assert!(output.contains("app.example"), "{output}");
    assert!(output.contains("e0 application \"Example\""), "{output}");
    assert!(output.contains("e1 button \"Continue\" #continue-button"), "{output}");
    assert_eq!(fake.harness.errors(), "");
}

#[tokio::test]
async fn snapshot_json_stays_the_full_canonical_snapshot() {
    let fake = Fake::new();
    let arguments = ["snapshot", "--app", "app.example", "--device", "ios:explicit", "--json"];
    assert_eq!(run(&fake, &arguments).await, 0);
    assert_eq!(fake.harness.calls(), ["capturePerceptionSnapshot:ios:explicit:app.example"]);
    assert_eq!(fake.harness.json()["data"]["elements"].as_array().map(Vec::len), Some(2));
}

#[test]
fn commands_expose_only_their_deliberate_arguments() {
    let line = |arguments: &[&str]| parsed(arguments).unwrap_or_else(|exit| panic!("{}", exit.stderr));
    let screen = line(&["screen", "--device", "ios:one", "--json"]);
    assert!(screen.starts_with("ScreenInfoCommand {"), "{screen}");
    assert!(screen.contains("device: Some(\"ios:one\")") && screen.contains("json: true"), "{screen}");
    let image = line(&["screen", "image", "capture.png", "--force", "--json"]);
    assert!(image.starts_with("ScreenImageCommand {"), "{image}");
    assert!(image.contains("output_path: \"capture.png\""), "{image}");
    assert!(image.contains("force: true") && image.contains("json: true"), "{image}");
    let snapshot = line(&["snapshot", "--app", "app.example", "--device", "ios:one"]);
    assert!(snapshot.starts_with("SnapshotCommand {"), "{snapshot}");
    assert!(snapshot.contains("app: Some(\"app.example\")"), "{snapshot}");
    assert!(snapshot.contains("device: Some(\"ios:one\")"), "{snapshot}");
}

fn flat_png(width: u32, height: u32) -> Vec<u8> {
    let image = image::RgbaImage::from_pixel(width, height, image::Rgba([51, 102, 204, 255]));
    let mut data = std::io::Cursor::new(Vec::new());
    image.write_to(&mut data, image::ImageFormat::Png).unwrap();
    data.into_inner()
}

#[tokio::test]
async fn screenshot_reduces_by_the_path_extension_and_never_renames_and_native_needs_png() {
    let png = flat_png(1206, 2622);
    let take = async |arguments: &[&str]| {
        let mut fake = Fake::new();
        fake.screenshot = screenshot(png.clone());
        fake.harness.current_directory = PathBuf::from("/tmp");
        let mut line = vec!["screen", "image"];
        line.extend_from_slice(arguments);
        line.extend(["--device", "ios:explicit", "--json"]);
        let code = run(&fake, &line).await;
        let written = locked(&fake.harness.files).first().cloned();
        (code, written)
    };

    let (code, reduced) = take(&["capture.png"]).await;
    let (path, data, _) = reduced.unwrap();
    assert_eq!((code, path), (0, PathBuf::from("/tmp/capture.png")));
    assert!(data.starts_with(&[0x89, 0x50, 0x4E, 0x47]));
    let decoded = image::load_from_memory(&data).unwrap();
    assert_eq!(decoded.width().max(decoded.height()), 1024);

    let (_, jpeg) = take(&["capture.jpg"]).await;
    let (path, data, _) = jpeg.unwrap();
    assert_eq!(path, PathBuf::from("/tmp/capture.jpg"));
    assert!(data.starts_with(&[0xFF, 0xD8, 0xFF]));

    let (_, native) = take(&["capture.png", "--resolution", "native"]).await;
    assert_eq!(native.unwrap().1, png);

    assert_ne!(take(&["capture.jpg", "--resolution", "native"]).await.0, 0);
    assert_ne!(take(&["capture"]).await.0, 0);
    assert_ne!(take(&["a.png", "--resolution", "x"]).await.0, 0);
}

#[tokio::test]
async fn snapshot_accepts_an_implicit_target() {
    let fake = Fake::new();
    *locked(&fake.harness.client_instance_id) = None;
    assert_eq!(run(&fake, &["snapshot"]).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), ["captureAgentPerceptionSnapshot:@started:focus"]);
}

#[test]
fn an_explicit_app_and_a_screen_image_path_require_values() {
    for arguments in [&["screen", "image"][..], &["snapshot", "--app"][..]] {
        assert_eq!(parsed(arguments).unwrap_err().code, 64, "{arguments:?}");
    }
}

#[tokio::test]
async fn capture_show_includes_the_export_receipt_and_missing_audio_while_list_omits_the_export_history() {
    let fake = || {
        let mut fake = Fake::new();
        fake.capture = Some(capture());
        fake
    };
    let show = fake();
    assert_eq!(run(&show, &["capture", "show", CAPTURE_ID]).await, 0, "{}", show.harness.errors());
    let output = show.harness.output();
    assert!(output.contains(&format!("Export {EXPORT_ID}  rendering  42%")), "{output}");
    assert!(output.contains("125 ms at 600 ms"), "{output}");

    let shown = fake();
    assert_eq!(run(&shown, &["capture", "show", CAPTURE_ID, "--json"]).await, 0);
    let export = shown.harness.json()["data"]["exports"][0].clone();
    assert_eq!((export["exportId"].clone(), export["progress"].clone()), (json!(EXPORT_ID), json!(42)));

    let list = fake();
    assert_eq!(run(&list, &["capture", "list", "--json"]).await, 0);
    assert!(list.harness.output().contains(CAPTURE_ID));
    assert!(!list.harness.output().contains(EXPORT_ID));
}

fn export(path: &str) -> CaptureExport {
    CaptureExport {
        export_id: Some(EXPORT_ID.to_owned()),
        capture_id: "capture".to_owned(),
        kind: CaptureKind::Video,
        path: path.to_owned(),
        width: 100,
        height: 200,
        byte_count: 4,
        codec: None,
        duration_milliseconds: Some(300),
        frames: Some(9),
        captions: None,
    }
}

#[tokio::test]
async fn the_exported_copy_has_the_local_path_and_the_original_export_id() {
    let folder = std::env::temp_dir().join(format!("trail-export-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&folder).unwrap();
    let source = folder.join("source.mp4");
    let destination = folder.join("copy.mp4").display().to_string();
    std::fs::write(&source, "clip").unwrap();
    let mut fake = Fake::new();
    fake.export = Some(export(&source.display().to_string()));
    fake.capture = Some(capture());

    let arguments = ["capture", "export", CAPTURE_ID, "--output", &destination, "--json"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    let data = fake.harness.json()["data"].clone();
    assert_eq!((data["path"].clone(), data["exportId"].clone()), (json!(destination), json!(EXPORT_ID)));

    std::fs::remove_file(&destination).unwrap();
    let human = ["capture", "export", CAPTURE_ID, "--output", &destination];
    assert_eq!(run(&fake, &human).await, 0);
    assert!(fake.harness.output().contains(&format!("Export {EXPORT_ID}  completed")));
    // This Capture keeps no frame, and the export asked for one by default.
    assert!(fake.harness.errors().contains("capture_without_frame"), "{}", fake.harness.errors());
    std::fs::remove_dir_all(folder).unwrap();
}

#[test]
fn pauses_takes_skip_or_keep_and_leaves_the_default_to_the_daemon() {
    let line = |extra: &[&str]| {
        let mut arguments = vec!["capture", "export", CAPTURE_ID];
        arguments.extend_from_slice(extra);
        parsed(&arguments)
    };
    assert!(line(&[]).unwrap().contains("pauses: None"));
    assert!(line(&["--pauses", "skip"]).unwrap().contains("pauses: Some(Skip)"));
    assert!(line(&["--pauses", "keep"]).unwrap().contains("pauses: Some(Keep)"));
    assert!(line(&["--pauses", "speed-up"]).is_err());
}

#[tokio::test]
async fn an_occupied_output_path_is_refused_before_requesting_a_capture_export() {
    let destination = std::env::temp_dir().join(format!("trail-occupied-{}", uuid::Uuid::new_v4()));
    std::fs::write(&destination, "existing").unwrap();
    let fake = Fake::new();
    let path = destination.display().to_string();
    let arguments = ["capture", "export", CAPTURE_ID, "--output", &path, "--json"];
    assert_ne!(run(&fake, &arguments).await, 0);
    let error = fake.harness.json()["error"].clone();
    assert_eq!(error["code"], json!("invalid_argument"));
    assert_eq!(error["message"], json!("The output file already exists. Pass --force to replace it."));
    assert_eq!(error["details"], json!([{"key": "outputPath", "value": path}]));
    assert_eq!(fake.harness.calls(), Vec::<String>::new());
    assert_eq!(std::fs::read(&destination).unwrap(), b"existing");
    std::fs::remove_file(destination).unwrap();
}

#[test]
fn an_export_says_when_what_it_asked_for_needs_a_frame() {
    let framed = |framed: bool| CaptureExportOptions { framed: Some(framed), ..CaptureExportOptions::default() };
    assert!(capture().unframed_note(&framed(true)).unwrap().contains("no frame for this device"));
    assert_eq!(capture().unframed_note(&framed(false)), None);
    let background = CaptureExportOptions { background: Some("#102030".to_owned()), ..framed(false) };
    assert!(capture().unframed_note(&background).unwrap().contains("without the frame"));
    // A foldable has its 3D model for a frame.
    let foldable = Capture { foldable: true, ..capture() };
    assert_eq!(
        foldable.unframed_note(&CaptureExportOptions { background: Some("#102030".to_owned()), ..framed(true) }),
        None
    );
}
