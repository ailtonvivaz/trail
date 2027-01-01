use std::path::PathBuf;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use trail_api as api;
use trail_base::{DeviceId, TrailErrorCode};
use trail_daemon_services::*;
use trail_diagnostics::*;
use trail_network::*;
use trail_react_native::*;
use trail_runtime::*;
use trail_tools::*;

use super::*;
use crate::core::wire_error;

fn version() -> api::ProtocolVersion {
    api::ProtocolVersion::CURRENT
}

fn device() -> DeviceId {
    DeviceId::parse("ios-simulator:00008150-001A2B3C4D5E6F70").unwrap()
}

fn date(seconds: u64) -> SystemTime {
    UNIX_EPOCH + Duration::from_secs(seconds)
}

fn texts<T: serde::Serialize>(value: &T) -> serde_json::Value {
    serde_json::to_value(value).unwrap()
}

#[test]
fn a_cold_boot_error_keeps_only_the_details_a_caller_can_act_on() {
    let error = trail_base::TrailError::new(TrailErrorCode::CapabilityUnavailable, "Needs a cold boot.")
        .detail("requiredFlag", "-camera-back webcam1")
        .detail("sourceKind", "webcam")
        .detail("privateState", "must-not-cross-wire");

    let details = wire_error(&error, "c").envelope.error.details;

    let keys: Vec<_> = details.iter().map(|detail| detail.key.as_str()).collect();
    assert_eq!(keys, ["requiredFlag", "sourceKind"]);
}

#[test]
fn a_camera_description_keeps_its_cold_boot_semantics() {
    let source = CameraDescriptionResult {
        device_id: device(),
        session_id: "session-camera".into(),
        generation: 4,
        description: CameraCapabilityDescription {
            supported_sources: CameraSourceKind::ALL.to_vec(),
            requires_cold_boot: vec![CameraSourceKind::Video, CameraSourceKind::Webcam],
            fit_sources: vec![CameraSourceKind::Image, CameraSourceKind::Video],
            mirror_sources: Vec::new(),
            cold_boot_policy: CameraColdBootPolicy::UserApprovalRequired,
            cold_boot_hint: Some("-camera-back imagefile:/tmp/trail/source.png".into()),
            applies_on: CameraApplyTiming::NextCameraOpen,
            surfaces: Vec::new(),
            preview_origin: Some(CameraPreviewOrigin::InjectedSource),
            frame: Some(CameraFrameGeometry {
                width: 640,
                height: 480,
                safe_area: None,
                source: CameraFrameGeometrySource::PlatformDictated,
            }),
            runtime: CameraRuntimeSnapshot {
                state: CameraRuntimeState::Off,
                has_qr_code: None,
                capture_state: None,
                active_source: None,
                pending_source: None,
                application_id: None,
                process_id: None,
                diagnostic: None,
            },
            warnings: Vec::new(),
        },
    };

    let wire = texts(&camera_description(&source, "c", version()).unwrap().description);

    assert_eq!(wire["requiresColdBoot"], serde_json::json!(["video", "webcam"]));
    assert_eq!(wire["fitSources"], serde_json::json!(["image", "video"]));
    assert_eq!(wire["mirrorSources"], serde_json::json!([]));
    assert_eq!(wire["coldBootPolicy"], "user-approval-required");
    assert_eq!(wire["appliesOn"], "next-camera-open");
    assert_eq!(wire["previewOrigin"], "injected-source");
    assert_eq!(wire["frame"]["source"], "platform-dictated");
}

#[test]
fn preview_headers_carry_the_origin_and_safe_area() {
    let preview = CameraPreviewResult {
        device_id: device(),
        session_id: "session-camera".into(),
        generation: 5,
        frame: Some(CameraPreviewFrame {
            format: CameraPreviewFormat::Png,
            data: vec![1],
            width: 640,
            height: 480,
            origin: CameraPreviewOrigin::InjectedSource,
            safe_area: CameraFrameRect { x: 0, y: 0, width: 360, height: 480 },
        }),
    };

    let headers = camera_preview_headers(&preview, "c", version()).unwrap();

    let header = |name: &str| headers.iter().find(|(key, _)| *key == name).map(|(_, value)| value.as_str());
    assert_eq!(header("X-Trail-Camera-Preview-Origin"), Some("injected-source"));
    assert_eq!(header("X-Trail-Safe-Area-Width"), Some("360.0"));
    assert_eq!(header("X-Trail-Safe-Area-Height"), Some("480.0"));
}

fn crash(frames: i64) -> CrashReport {
    CrashReport {
        id: "crash-1".into(),
        device_id: device(),
        application_id: Some("com.example.app".into()),
        process_name: "Example App".into(),
        pid: Some(42),
        process_role: CrashProcessRole::Application,
        discovery: CrashDiscovery::Live,
        kind: CrashKind::ObjcException,
        completeness: CrashCompleteness::Provisional,
        pending_reason: Some(CrashPendingReason::AwaitingSystemReport),
        occurred_at: date(1_800_000_000),
        exception: Some(CrashException::new(Some("EXC_CRASH".into()), Some("SIGABRT".into()), None, None, None)),
        message: Some("Uncaught exception".into()),
        crashed_thread: Some(CrashThread::new(
            Some(0),
            None,
            None,
            (0..frames)
                .map(|index| CrashFrame {
                    index,
                    image: Some("Example".into()),
                    symbol: Some(format!("f{index}")),
                    symbol_offset: None,
                    image_offset: Some(index as u64 * 16),
                    file: None,
                    line: None,
                    raw: None,
                })
                .collect(),
        )),
        exception_frames: None,
        javascript_frames: Some(vec![JavaScriptStackFrame::new(
            Some("App".into()),
            Some("index.bundle".into()),
            Some(3),
            Some(9),
            true,
        )]),
        application: None,
        os_version: None,
        system_report_id: None,
        sources: vec![CrashSource::new(
            CrashSourceKind::ProcessExit,
            Some("pid 42".into()),
            None,
            None,
            date(1_800_000_000),
            None,
        )],
    }
}

#[test]
fn a_crash_summary_is_bounded_and_the_report_keeps_everything() {
    let report = crash(20);

    let summary = crash_summary(&report);
    assert_eq!(summary.frames.len(), CrashReportSummary::LEADING_FRAME_COUNT);
    assert_eq!(summary.kind, api::CrashKind::ObjcException);
    assert_eq!(summary.exception.unwrap().r#type.as_deref(), Some("EXC_CRASH"));
    assert!(summary.application.is_none());

    let full = crash_report(&report);
    let frames = full.crashed_thread.unwrap().frames;
    assert_eq!(frames.len(), 20);
    assert_eq!(frames.last().unwrap().image_offset, Some(19 * 16));
    assert_eq!(full.javascript_frames.unwrap()[0].internal, Some(true));
    assert_eq!(full.sources[0].kind, api::CrashSourceKind::ProcessExit);
}

#[test]
fn a_crash_listing_without_a_limit_stays_without_one() {
    assert_eq!(crash_filter(None, None, None, None, None).limit, None);
    assert!(crash_filter(None, Some("a".into()), None, Some(true), Some(5)).include_system);
}

#[test]
fn log_coverage_start_is_sent_only_when_known() {
    let result = |coverage_start| LogBackfillResult {
        device_id: device(),
        session_id: "s".into(),
        generation: 1,
        request: LogBackfillRequest::new(LogBackfillScope::Device, None, 100, 60, None).unwrap(),
        entries: Vec::new(),
        truncated: false,
        dropped_line_count: 0,
        diagnostics: Vec::new(),
        coverage_start,
    };

    let with = log_backfill(&result(Some(date(1_790_000_000))), "c", version()).unwrap();
    let without = log_backfill(&result(None), "c", version()).unwrap();

    assert_eq!(with.coverage_start.as_deref(), Some("2026-09-21T14:13:20Z"));
    assert_eq!(without.coverage_start, None);
}

#[test]
fn a_log_entry_carries_its_source_and_javascript_stack() {
    let entry = LogEntry {
        raw: "{}".into(),
        severity: LogSeverity::Error,
        source_timestamp: None,
        source_level: None,
        message: "boom".into(),
        tag: None,
        process: None,
        subsystem: None,
        category: None,
        process_id: None,
        thread_id: None,
        source: LogSource::Javascript,
        javascript: Some(JavaScriptLogDetail::new(
            Some("error".into()),
            false,
            vec![JavaScriptStackFrame::new(Some("f".into()), Some("/app.bundle".into()), Some(3), Some(9), false)],
        )),
    };

    let wire = log_entry(&entry);

    assert_eq!(wire.source, Some(api::LogSource::Javascript));
    assert_eq!(wire.javascript.unwrap().stack[0].line, Some(3));
}

#[test]
fn an_enrollment_carries_the_sensor() {
    let result = BiometricEnrollmentResult {
        device_id: device(),
        session_id: "s".into(),
        generation: 1,
        enrolled: true,
        sensor: Some(BiometricModality::Fingerprint),
    };

    let wire = biometric_enrollment(&result, "c", version()).unwrap();

    assert_eq!(wire.sensor, Some(api::BiometricModality::Fingerprint));
}

#[test]
fn a_displaced_react_native_target_says_so() {
    let status = ReactNativeStatus {
        state: ReactNativeInspectionState::Displaced,
        metro: Some(MetroEndpoint::new(8082)),
        target: None,
    };

    let wire = react_native_status(&status, &device(), "com.example.app", "c", version());

    assert_eq!(wire.state.as_str(), "displaced");
}

#[test]
fn the_rotor_crosses_the_wire_and_its_absence_stays_absent() {
    let cursor = |rotor: Option<&str>| ScreenReaderCursor {
        element_id: Some("e5".into()),
        frame: None,
        label: None,
        application_id: None,
        rotor: rotor.map(str::to_owned),
    };

    assert_eq!(screen_reader_cursor(&cursor(Some("Headings"))).rotor.as_deref(), Some("Headings"));
    assert_eq!(screen_reader_cursor(&cursor(None)).rotor, None);
}

fn regional(capabilities: RegionalCapabilities) -> RegionalSettings {
    RegionalSettings {
        languages: vec!["en-US".into()],
        region: Some("US".into()),
        time_zone: RegionalTimeZone::Automatic,
        effective_time_zone: "America/Sao_Paulo".into(),
        clock: RegionalClock::new(RegionalTimeMode::Automatic, None).unwrap(),
        device_time: date(0),
        capabilities,
    }
}

#[test]
fn a_wire_change_set_becomes_the_core_one() {
    let changes = regional_changes(&api::RegionalChanges {
        languages: Some(vec!["pt-BR".into()]),
        region: None,
        time_zone: Some(api::RegionalTimeZone { automatic: Some(true), identifier: None }),
        clock: Some(api::RegionalClock {
            mode: api::RegionalTimeMode::StatusBar,
            custom_time: Some("2026-12-25T00:01:00Z".into()),
        }),
    })
    .unwrap();

    assert_eq!(changes.time_zone, Some(RegionalTimeZone::Automatic));
    assert_eq!(changes.clock.unwrap().mode, RegionalTimeMode::StatusBar);
}

#[test]
fn a_zone_with_neither_value_or_a_clock_without_its_time_is_refused() {
    let change = |time_zone, clock| api::RegionalChanges { languages: None, region: None, time_zone, clock };
    let empty_zone = api::RegionalTimeZone { automatic: None, identifier: None };
    let clock = api::RegionalClock { mode: api::RegionalTimeMode::StatusBar, custom_time: None };

    assert!(regional_changes(&change(Some(empty_zone), None)).is_err());
    assert!(regional_changes(&change(None, Some(clock))).is_err());
}

#[test]
fn a_preview_answers_without_a_receipt() {
    let preview = RegionalPreviewResult {
        device_id: device(),
        session_id: "s".into(),
        generation: 1,
        settings: regional(RegionalCapabilities::ios_simulator()),
        pending: RegionalChanges { languages: None, region: Some("BR".into()), time_zone: None, clock: None },
        effect: RegionalEffect { restarts_home_screen: true, relaunches_application: true },
    };

    let wire = texts(&regional_preview_response(&preview, "c", version()).unwrap());

    assert!(wire.get("receipt").is_none());
    assert_eq!(wire["pending"]["region"], "BR");
    assert_eq!(wire["effect"]["restartsHomeScreen"], true);
    assert_eq!(wire["settings"]["timeZone"]["automatic"], true);
    let capabilities = &wire["settings"]["capabilities"];
    assert_eq!(capabilities["timeModes"], serde_json::json!(["automatic", "statusBar"]));
    assert_eq!(capabilities["homeScreenRestartFields"], serde_json::json!(["languages", "region", "timeZone"]));
    assert_eq!(
        capabilities["applicationRelaunchFields"],
        serde_json::json!(["languages", "region", "timeZone", "applicationTime"])
    );
}

#[test]
fn regional_capabilities_cross_the_wire() {
    let supported = RegionalCapabilities::android_emulator().with(Some(RegionalSupport {
        languages: Some(vec!["en".into()]),
        regions: Some(vec!["US".into()]),
        language_regions: None,
        time_zones: Some(vec!["UTC".into()]),
    }));
    let wire = |capabilities| regional_settings(&regional(capabilities)).capabilities;

    assert_eq!(wire(supported).supported.unwrap().languages, Some(vec!["en".into()]));
    assert_eq!(wire(RegionalCapabilities::ios_device()).read_only_fields, Some(vec![api::RegionalField::TimeZone]));
    assert_eq!(wire(RegionalCapabilities::ios_simulator()).read_only_fields, Some(Vec::new()));
    assert_eq!(wire(RegionalCapabilities::android_device()).platform, api::RegionalPlatform::AndroidDevice);
    assert_eq!(wire(RegionalCapabilities::ios_device()).platform, api::RegionalPlatform::IOSDevice);
}

#[test]
fn audio_gaps_cover_each_touched_millisecond_once() {
    let gap = |start_nanoseconds, duration_nanoseconds| ScreenAudioGap { start_nanoseconds, duration_nanoseconds };

    let gaps = audio_gaps(&[gap(3_900_000, 50_000), gap(1_900_000, 1_900_000), gap(5_000_000, 1_000_000)]).unwrap();

    let ranges: Vec<_> = gaps.iter().map(|gap| (gap.start_milliseconds, gap.duration_milliseconds)).collect();
    assert_eq!(ranges, [(1, 3), (5, 1)]);
    assert!(audio_gaps(&[gap(u64::MAX, 1)]).is_err());
}

#[test]
fn a_capture_is_named_by_exactly_one_of_an_id_and_an_absolute_path() {
    assert_eq!(
        capture_reference(Some("01M66EEAKTB3TXZXX72CD7QS49"), None).unwrap(),
        DaemonCaptureReference::Id("01M66EEAKTB3TXZXX72CD7QS49".into())
    );
    let absolute = std::path::absolute("/tmp/a.trailcapture").unwrap();
    assert_eq!(capture_reference(None, absolute.to_str()).unwrap(), DaemonCaptureReference::Path(absolute.clone()));
    assert!(capture_reference(None, Some("relative.trailcapture")).is_err());
    assert!(capture_reference(Some("x"), absolute.to_str()).is_err());
    assert!(capture_reference(None, None).is_err());
}

fn export_request(captions: Option<bool>, pauses: Option<api::CapturePauses>) -> api::CaptureExportRequest {
    api::CaptureExportRequest {
        export_id: None,
        capture_id: Some("01J0000000000000000000000A".into()),
        path: None,
        framed: None,
        background: None,
        aspect: None,
        touches: None,
        touch_color: None,
        codec: None,
        captions,
        pauses,
    }
}

#[test]
fn an_export_keeps_captions_and_skips_pauses_unless_asked_otherwise() {
    let options = |captions, pauses| capture_export_options(&export_request(captions, pauses)).unwrap();

    assert!(options(None, None).captions);
    assert!(!options(Some(false), None).captions);
    assert_eq!(options(None, None).pauses, None);
    assert_eq!(options(None, Some(api::CapturePauses::Skip)).pauses, Some(StillStretchHandling::Skip));
    assert_eq!(options(None, Some(api::CapturePauses::Keep)).pauses, Some(StillStretchHandling::Keep));
}

#[test]
fn an_export_color_is_six_hex_digits() {
    let mut request = export_request(None, None);
    request.background = Some("none".into());
    request.touch_color = Some("#FF0080".into());
    let options = capture_export_options(&request).unwrap();
    assert_eq!(options.background, None);
    assert_eq!(options.touch_color.red, 1.0);

    request.touch_color = Some("FF0080".into());
    assert!(capture_export_options(&request).is_err());
}

#[test]
fn only_a_video_export_says_whether_it_has_captions() {
    let export = |kind| DaemonCaptureExport {
        capture_id: "01J0000000000000000000000A".into(),
        kind,
        file: PathBuf::from("/tmp/a.mp4"),
        width: 1,
        height: 1,
        byte_count: 1,
        codec: None,
        duration_nanoseconds: None,
        frames: None,
        captions: true,
        export_id: None,
    };

    assert_eq!(capture_export(&export(DaemonCaptureKind::Video)).unwrap().captions, Some(true));
    assert_eq!(capture_export(&export(DaemonCaptureKind::Image)).unwrap().captions, None);
}

fn video_capture(video: DaemonCaptureVideo) -> DaemonCaptureStatus {
    let manifest = DaemonCaptureManifest {
        format_version: DaemonCaptureFormat::CURRENT,
        writer: DaemonCaptureWriter::current(),
        id: "01J0000000000000000000000A".into(),
        kind: DaemonCaptureKind::Video,
        title: None,
        created_at: date(1_800_000_000),
        device: DaemonCaptureDevice {
            id: None,
            platform: "ios".into(),
            kind: "simulator".into(),
            name: Some("iPhone 17 Pro".into()),
            os: None,
            foldable: false,
            hardware_model: None,
        },
        app: None,
        screen: None,
        image: None,
        video: Some(video),
        fold: None,
        view: None,
        frame: None,
        preview: None,
    };
    DaemonCaptureStatus::resting(manifest, "/tmp")
}

#[test]
fn a_capture_serves_captions_stretches_and_interruptions_in_milliseconds() {
    let mut video = DaemonCaptureVideo::new("video/timeline.jsonl");
    video.captions = Some(vec![ScreenVideoCaption {
        text: "OK".into(),
        start: 3_000_000_000,
        end: 3_500_000_000,
        whole_end: Some(4_200_000_000),
    }]);
    video.still_stretches =
        Some(vec![ScreenVideoStretch { start_nanoseconds: 1_000_000_000, duration_nanoseconds: 3_500_000_000 }]);
    let interruption = |start_nanoseconds, duration_nanoseconds, code: &str| DaemonCaptureInterruption {
        start_nanoseconds,
        duration_nanoseconds,
        code: code.into(),
    };
    video.interruptions = Some(vec![
        interruption(2_000_000_000, Some(3_200_000_000), "runner_unavailable"),
        interruption(10_000_000_000, None, "from_a_newer_trail"),
    ]);

    let wire = capture(&video_capture(video)).unwrap().video.unwrap();

    let caption = &wire.captions.unwrap()[0];
    assert_eq!(
        (caption.start_milliseconds, caption.end_milliseconds, caption.whole_end_milliseconds),
        (3_000, 3_500, Some(4_200))
    );
    let stretch = &wire.still_stretches.unwrap()[0];
    assert_eq!((stretch.start_milliseconds, stretch.duration_milliseconds), (1_000, 3_500));
    let interruptions = wire.interruptions.unwrap();
    assert_eq!(interruptions[0].code, api::ErrorCode::RunnerUnavailable);
    assert_eq!(interruptions[0].duration_milliseconds, Some(3_200));
    assert_eq!(interruptions[1].code, api::ErrorCode::Internal);
    assert_eq!(interruptions[1].duration_milliseconds, None);
}

#[test]
fn a_video_that_lost_nothing_has_no_such_fields() {
    let wire = capture(&video_capture(DaemonCaptureVideo::new("video/timeline.jsonl"))).unwrap();

    let video = wire.video.unwrap();
    assert!(video.captions.is_none() && video.still_stretches.is_none() && video.interruptions.is_none());
    assert_eq!(wire.phase, api::CapturePhase::Interrupted);
}

fn accessibility_node(index: usize, role: &str) -> AccessibilityNodeInit {
    AccessibilityNodeInit {
        index,
        parent_index: index.checked_sub(1),
        depth: index,
        role: Some(role.into()),
        ..AccessibilityNodeInit::default()
    }
}

fn geometry() -> ScreenGeometry {
    let viewport = ScreenRect::new(0.0, 0.0, 402.0, 874.0).unwrap();
    ScreenGeometry::new(viewport, None, 3.0, None, None, None).unwrap()
}

#[test]
fn a_hit_test_carries_the_activation_point_and_check_state() {
    let node = AccessibilityNode::new(AccessibilityNodeInit {
        activation_point_in_screen_points: Some(ScreenPoint::new(336.5, 160.3).unwrap()),
        heading: Some(false),
        checkable: Some(true),
        checked: Some(true),
        ..accessibility_node(0, "AXCheckBox")
    })
    .unwrap();
    let result = AccessibilityHitTestResult {
        device_id: device(),
        session_id: "s".into(),
        generation: 1,
        point: NormalizedPoint::new(0.5, 0.2).unwrap(),
        geometry: geometry(),
        node: Some(node),
    };

    let wire = accessibility_hit_test(&result, "c", version()).unwrap().node.unwrap();

    let point = wire.activation_point_in_screen_points.unwrap();
    assert_eq!((point.x, point.y), (336.5, 160.3));
    assert_eq!((wire.heading, wire.checkable, wire.checked), (Some(false), Some(true), Some(true)));
}

#[test]
fn the_accessibility_tree_crosses_the_wire_nested_without_empty_keys() {
    let nodes = [
        accessibility_node(0, "AXApplication"),
        accessibility_node(1, "AXGroup"),
        AccessibilityNodeInit {
            subrole: Some("AXSwitch".into()),
            label: Some("Wi-Fi".into()),
            value: Some("1".into()),
            checkable: Some(true),
            checked: Some(true),
            ..accessibility_node(2, "AXCheckBox")
        },
    ]
    .map(|node| AccessibilityNode::new(node).unwrap());
    let payload = AccessibilityTreePayload::new(
        geometry(),
        nodes.to_vec(),
        Some("com.example.app".into()),
        Some("probe_limit".into()),
        None,
    )
    .unwrap();
    let result = AccessibilityTreeResult {
        device_id: device(),
        session_id: "s".into(),
        generation: 1,
        document: AccessibilityTreeBuilder::document(
            &payload,
            device().namespace(),
            &AccessibilityTreeOptions::standard(),
        ),
    };

    let wire = texts(&accessibility_tree(&result, "c", version()).unwrap());

    assert_eq!(wire["platform"], "ios");
    assert_eq!(wire["collapsedElements"], 1);
    assert_eq!(wire["elementCount"], 2);
    assert_eq!(wire["truncation"], "probe_limit");
    let app = &wire["elements"][0];
    let toggle = &app["children"][0];
    assert_eq!(toggle["id"], "e2");
    assert_eq!(toggle["role"], "switch");
    assert_eq!(toggle["traits"], serde_json::json!(["checkable", "checked"]));
    assert_eq!(toggle["readingOrder"], 1);
    assert!(app.get("traits").is_none());
    assert!(toggle.get("children").is_none());
}

#[test]
fn a_tree_an_iphone_had_no_time_to_finish_says_so_in_the_contracts_words() {
    let nodes = vec![AccessibilityNode::new(accessibility_node(0, "AXApplication")).unwrap()];
    let payload = AccessibilityTreePayload::new(geometry(), nodes, None, Some("time_budget".into()), None).unwrap();
    let options = AccessibilityTreeOptions::standard();
    let result = AccessibilityTreeResult {
        device_id: device(),
        session_id: "s".into(),
        generation: 1,
        document: AccessibilityTreeBuilder::document(&payload, device().namespace(), &options),
    };
    assert_eq!(texts(&accessibility_tree(&result, "c", version()).unwrap())["truncation"], "probe_limit");
}

fn request(flow: &str, url: &str) -> NetworkEvent {
    NetworkEvent::request(flow, "2026-08-02T12:00:00Z", None, "POST", url, Default::default(), None).unwrap()
}

fn query<'a>(
    operation: api::NetworkFlowQueryOperation,
    flow_id: Option<&'a str>,
    matches: Option<NetworkFlowMatcher<'a>>,
) -> NetworkFlowQuery<'a> {
    NetworkFlowQuery { operation, flow_id, limit: 5, matches }
}

fn flows(events: &[NetworkEvent], query: &NetworkFlowQuery<'_>) -> api::NetworkFlowQueryResponse {
    let retained = RetainedNetworkEvents { events, dropped_count: 0, active: true };
    network_flow_query_response(&device(), "traffic", query, retained, "c", version()).unwrap()
}

#[test]
fn a_flow_list_filters_before_the_limit_keeps_the_newest_matches() {
    let mut events = vec![request("api", "https://api.example.com/orders")];
    events.extend((0..30).map(|index| request(&format!("t{index}"), "https://telemetry.example.com/e")));
    let api_only = |flow: &[&NetworkEvent]| flow.iter().any(|event| event.flow_id == "api");
    let list = api::NetworkFlowQueryOperation::List;

    let filtered = flows(&events, &query(list, None, Some(&api_only)));
    let unfiltered = flows(&events, &query(list, None, None));

    let ids = |response: api::NetworkFlowQueryResponse| {
        response.flows.into_iter().map(|flow| flow.flow_id).collect::<Vec<_>>()
    };
    assert_eq!(ids(filtered), ["api"]);
    assert_eq!(ids(unfiltered), ["t29", "t28", "t27", "t26", "t25"]);
}

#[test]
fn a_flow_detail_leaves_secrets_out() {
    let events = [request("flow", concat!("https://ada:password", "@", "example.com/v1?token=1#fragment"))];

    let detail = flows(&events, &query(api::NetworkFlowQueryOperation::Detail, Some("flow"), None));

    assert_eq!(detail.events.len(), 1);
    let wire = serde_json::to_string(&detail).unwrap();
    for secret in ["password", "token", "fragment"] {
        assert!(!wire.contains(secret), "{secret}");
    }
}

#[test]
fn a_detail_of_a_flow_that_is_not_retained_is_not_found() {
    let retained = RetainedNetworkEvents { events: &[], dropped_count: 0, active: true };
    let query = query(api::NetworkFlowQueryOperation::Detail, Some("gone"), None);

    let error = network_flow_query_response(&device(), "traffic", &query, retained, "c", version()).unwrap_err();

    assert_eq!(error.code, TrailErrorCode::TargetNotFound);
}

#[test]
fn every_performance_note_has_a_wire_code_with_the_same_raw_value_and_an_english_text() {
    for note in PerformanceNote::ALL {
        let code: api::PerformanceNoteCode =
            serde_json::from_value(serde_json::json!(note.as_str())).expect("a wire code");
        assert_eq!(serde_json::to_value(code).unwrap(), serde_json::json!(note.as_str()));
        assert!(!note.text().is_empty());
    }
}
