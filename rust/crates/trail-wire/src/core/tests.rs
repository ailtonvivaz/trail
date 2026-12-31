use super::*;
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};
use time::OffsetDateTime;
use trail_api::ProtocolVersion;
use trail_application::{ApplicationDetails, InstalledApplication};
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailErrorDetail, TrailResult};
use trail_device::{
    AUTOMATIC_SELECTOR, DeviceDescriptor, DeviceDescriptorInit, DeviceDiscoverySnapshot, DeviceHolder,
    DeviceObservedState, DevicePlatform, DevicePose, DeviceReferenceCatalog, DeviceSelectionScope, HostPlatformSetup,
    HostPlatformSetupReason, HostReadinessProbe, HostReadinessReport, PhysicalDevicePairing,
    PhysicalDevicePairingDiagnostic, PhysicalDevicePairingMethod, PhysicalDevicePairingState,
    PhysicalDevicePairingTicket, resolve_device_selector,
};
use trail_runtime::{
    AgentPerceptionProjector, PerceptionProvenance, PerceptionRequest, PerceptionRole, PerceptionSnapshot,
    PerceptionSnapshotBuilder, PlatformPerceptionNode, PlatformPerceptionObservation, ScreenGeometry, ScreenRect,
    SessionClientKind,
};

fn to_json<T: serde::Serialize>(value: &T) -> Value {
    serde_json::to_value(value).expect("a contract value serializes")
}

fn from_json<T: serde::de::DeserializeOwned>(value: Value) -> T {
    serde_json::from_value(value).expect("a contract value decodes")
}

fn id(namespace: DeviceNamespace, native: &str) -> DeviceId {
    DeviceId::new(namespace, native).expect("a valid device id")
}

fn error(code: TrailErrorCode, details: &[(&str, &str)]) -> TrailError {
    details.iter().fold(TrailError::new(code, "Safe message."), |error, (key, value)| error.detail(*key, *value))
}

fn wire_details(error: &TrailError) -> Vec<(String, String)> {
    to_json(&safe_error_details(error))
        .as_array()
        .expect("a list")
        .iter()
        .map(|detail| {
            (
                detail["key"].as_str().unwrap_or_default().to_owned(),
                detail["value"].as_str().unwrap_or_default().to_owned(),
            )
        })
        .collect()
}

fn pairs(details: &[(&str, &str)]) -> Vec<(String, String)> {
    details.iter().map(|(key, value)| ((*key).to_owned(), (*value).to_owned())).collect()
}

#[test]
fn only_the_current_protocol_is_accepted() {
    assert!(negotiate_protocol_version(Some("0.12")).is_ok());
    for requested in ["1.105", "0.1", "0.2", "0.4", "0.5", "0.6", "0.7", "0.8", "0.9", "0.10", "0.11", "0.0", "2.0"] {
        let error = negotiate_protocol_version(Some(requested)).expect_err(requested);
        assert_eq!(error.code, TrailErrorCode::ProtocolMismatch);
        assert_eq!(error.detail_value("supported"), Some("0.12"));
    }
    for requested in [None, Some(""), Some("1"), Some("a.b"), Some("1.2.3")] {
        let error = negotiate_protocol_version(requested).expect_err("malformed");
        assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    }
}

#[test]
fn references_name_a_node() {
    for (reference, node) in [("e23", "node-23"), ("@e23", "node-23"), ("e0", "node-0")] {
        assert_eq!(AgentScreenReferences::element_identifier(reference).as_deref(), Some(node));
    }
    for text in ["", "e", "@", "23", "ex1", "node-23", "@@e1", "e-1"] {
        assert_eq!(AgentScreenReferences::element_identifier(text), None, "{text}");
    }
}

fn rect(x: f64, y: f64, width: f64, height: f64) -> ScreenRect {
    ScreenRect::new(x, y, width, height).expect("a valid rect")
}

fn snapshot(identifier: Option<&str>, label: Option<&str>) -> PerceptionSnapshot {
    let application = PlatformPerceptionNode::new(
        0,
        None,
        PerceptionRole::Application,
        "Application",
        rect(0.0, 0.0, 393.0, 852.0),
        true,
    );
    let mut button =
        PlatformPerceptionNode::new(1, Some(0), PerceptionRole::Button, "Button", rect(10.04, 20.06, 80.0, 44.0), true);
    button.accessibility_identifier = identifier.map(str::to_owned);
    button.label = label.map(str::to_owned);
    let geometry =
        ScreenGeometry::new(rect(0.0, 0.0, 393.0, 852.0), None, 3.0, None, None, None).expect("a valid geometry");
    PerceptionSnapshotBuilder::build(
        PlatformPerceptionObservation::new("com.example.app", geometry, vec![application, button]),
        &PerceptionRequest::new("com.example.app").expect("a valid request"),
        PerceptionProvenance {
            snapshot_id: "snapshot-1".to_owned(),
            device_id: id(DeviceNamespace::IosSimulator, "device"),
            session_id: "session-1".to_owned(),
            generation: 1,
            mutation_sequence: 0,
            captured_at_monotonic_nanoseconds: 1,
        },
    )
    .expect("a valid snapshot")
}

#[test]
fn a_recorded_screen_answers_per_reader() {
    let registry = AgentScreenReferences::default();
    let reader = |native: &str, kind, instance: &str| AgentScreenReader {
        device_id: id(DeviceNamespace::IosSimulator, native),
        kind,
        instance_id: instance.to_owned(),
    };
    let first = reader("A", SessionClientKind::Cli, "first");
    let second = reader("A", SessionClientKind::Cli, "second");
    let mcp = reader("A", SessionClientKind::Mcp, "first");
    let another = reader("B", SessionClientKind::Cli, "first");
    assert!(registry.resolve("@e1", &first).is_none());

    let pay = snapshot(Some("pay"), None);
    registry.record(&pay, &first);
    let element = pay.elements.iter().find(|element| element.element_id == "node-1").expect("node-1");
    let resolved = registry.resolve("e1", &first).expect("recorded");
    assert_eq!(resolved.stable_id, element.stable_id);
    assert_eq!(resolved.screen, pay.reference());
    for other in [&another, &second, &mcp] {
        assert!(registry.resolve("e1", other).is_none());
    }
    registry.record(&snapshot(Some("cancel"), None), &second);
    let changed = registry.resolve("e1", &second).expect("recorded");
    assert_ne!(changed.stable_id, element.stable_id);
    assert!(registry.resolve("e999", &first).is_none());
}

#[test]
fn system_sheet_hint_is_only_on_explicit_snapshots_that_support_it() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/86
    let mut screen = snapshot(None, None);
    screen.elements.truncate(1);
    let current = ProtocolVersion::CURRENT;
    assert_eq!(explicit_perception_snapshot(&screen, "c", current).unwrap().external_control_hint, None);
    screen.external_control = true;
    let older = ProtocolVersion { major: 0, minor: 10 };
    for body in [
        explicit_perception_snapshot(&screen, "c", older).unwrap(),
        perception_snapshot(&screen, "c", current).unwrap(),
    ] {
        assert!(to_json(&body).get("externalControlHint").is_none());
    }
}

#[test]
fn an_agent_projection_travels_lean_and_a_canonical_snapshot_whole() {
    let canonical = snapshot(None, Some("Go"));
    let agent = AgentPerceptionProjector::default().project(&canonical);
    let lean = to_json(&perception_snapshot(&agent, "c", ProtocolVersion::CURRENT).expect("lean"));
    let button = &lean["elements"][0];
    assert!(button.get("index").is_none() && button.get("depth").is_none());
    assert_eq!(button["stableId"].as_str().map(str::len), Some(23));
    assert_eq!(button["frameInScreenPoints"]["x"].as_f64(), Some(10.0));
    let tree = to_json(&perception_snapshot(&canonical, "c", ProtocolVersion::CURRENT).expect("tree"));
    for element in tree["elements"].as_array().expect("elements") {
        assert!(element.get("index").is_some() && element.get("depth").is_some());
        assert_eq!(element["stableId"].as_str().map(str::len), Some(71));
    }
}

#[test]
fn error_codes_keep_their_spelling_and_http_class() {
    use TrailErrorCode as Code;
    let cases = [
        (Code::DeviceNotFound, "device_not_found", 404, false),
        (Code::DeviceNotReady, "device_not_ready", 503, true),
        (Code::ApplicationNotRunning, "application_not_running", 409, true),
        (Code::TargetNotFound, "target_not_found", 404, false),
        (Code::TargetAmbiguous, "target_ambiguous", 409, false),
        (Code::TargetNotActionable, "target_not_actionable", 409, false),
        (Code::InputUnsupported, "input_unsupported", 422, false),
        (Code::ActionOutcomeUnknown, "action_outcome_unknown", 502, false),
        (Code::RunnerIncompatible, "runner_incompatible", 503, false),
        (Code::ClaimConflict, "claim_conflict", 409, false),
        (Code::DeviceControlConflict, "device_control_conflict", 409, true),
        (Code::Cancelled, "cancelled", 409, false),
        (Code::Timeout, "timeout", 504, true),
        (Code::SessionStale, "session_stale", 409, false),
        (Code::ObservationStale, "observation_stale", 409, true),
    ];
    for (code, raw, status, retryable) in cases {
        let source = error(code, &[("deviceId", "ios-simulator:matrix")]).retryable(retryable).cause(code);
        let mapped = wire_error(&source, "corr-error-matrix");
        let envelope = to_json(&mapped.envelope);
        assert_eq!(mapped.status_code, status, "{raw}");
        assert_eq!(envelope["error"]["code"], raw);
        assert_eq!(envelope["error"]["retryable"], retryable);
        assert_eq!(envelope["error"]["correlationId"], "corr-error-matrix");
        assert_eq!(envelope["error"]["causes"], json!([raw]));
    }
    assert_eq!(to_json(&error_code(Code::ScrollContainerNotFound)), "scroll_container_not_found");
}

#[test]
fn only_listed_detail_keys_leave_the_daemon() {
    let redacted = error(
        TrailErrorCode::RunnerUnavailable,
        &[
            ("deviceId", "ios-simulator:device"),
            ("cleanupResource", "android-emulator-frames"),
            ("cleanupCode", "timeout"),
            ("token", "must-not-cross-wire"),
            ("path", "/private/path"),
        ],
    );
    assert_eq!(wire_error(&redacted, "c").status_code, 503);
    assert_eq!(
        wire_details(&redacted),
        pairs(&[
            ("deviceId", "ios-simulator:device"),
            ("cleanupResource", "android-emulator-frames"),
            ("cleanupCode", "timeout"),
        ])
    );
    let scroll = error(
        TrailErrorCode::TargetNotFound,
        &[
            ("swipes", "6"),
            ("direction", "down"),
            ("containerId", "node-9"),
            ("reason", "end_of_list"),
            ("internalPath", "/Users/dev/secret"),
        ],
    );
    let keys: Vec<String> = wire_details(&scroll).into_iter().map(|(key, _)| key).collect();
    assert_eq!(keys, ["swipes", "direction", "containerId", "reason"]);
    for kept in [
        vec![("reason", "action_not_dispatched")],
        vec![("diagnostic", "adb_local_network_denied")],
        vec![("operation", "subprocess"), ("executable", "/usr/bin/xcodebuild")],
        vec![("reason", "untypeable_character"), ("unsupportedCharacter", "\u{1F600}"), ("characterOffset", "4")],
        vec![
            ("operation", "current"),
            ("capability", "location"),
            ("deviceId", "ios-simulator:device"),
            ("sessionId", "session-location"),
            ("generation", "7"),
            ("state", "unknown"),
        ],
    ] {
        let source = error(TrailErrorCode::CapabilityUnavailable, &kept);
        assert_eq!(wire_details(&source), pairs(&kept));
    }
    let unlisted = TrailError {
        details: vec![TrailErrorDetail::new("secret", "value")],
        ..TrailError::new(TrailErrorCode::Internal, "m")
    };
    assert!(wire_details(&unlisted).is_empty());
}

#[test]
fn a_refusal_to_choose_among_devices_names_them() {
    let started = |native: &str| {
        trail_device::testing::device(DeviceNamespace::IosSimulator, native, "iPhone 17", DeviceObservedState::Started)
    };
    let devices = [started("b"), started("a")];
    for selector in [AUTOMATIC_SELECTOR, "iPhone 17", "ios"] {
        let refused = resolve_device_selector(
            selector,
            DeviceSelectionScope::Started,
            &devices,
            &HashSet::new(),
            &DeviceReferenceCatalog::default(),
            &mut HashMap::new(),
        )
        .expect_err(selector);
        let candidates = [("candidateCount", "2"), ("candidate", "ios-simulator:a"), ("candidate", "ios-simulator:b")];
        assert_eq!(wire_details(&refused), pairs(&candidates), "{selector}");
    }
}

#[test]
fn a_held_device_names_its_holder() {
    let holder = DeviceHolder {
        process_id: 4242,
        data_home: "/Users/dev/Library/Application Support/Trail".to_owned(),
        executable: Some("/Applications/Trail.app/Contents/MacOS/traild".to_owned()),
        build_identity: Some("build-1".to_owned()),
        since_milliseconds: 1_700_000_000_000,
    };
    let device = id(DeviceNamespace::IosSimulator, "4C6A71AA-C208-467E-88F1-306E0BF46F65");
    let details: HashMap<_, _> = wire_details(&holder.in_use_error(&device, None)).into_iter().collect();
    assert_eq!(details["holderDataHome"], holder.data_home);
    assert_eq!(details["holderProcessId"], "4242");
    assert_eq!(details["holderSince"], "1700000000000");
    assert_eq!(details["holderExecutable"], "/Applications/Trail.app/Contents/MacOS/traild");
    assert_eq!(details["holderBuild"], "build-1");
}

#[test]
fn application_details_carry_data_access_and_distribution() {
    let application =
        InstalledApplication::new("com.example.app", "Sample", false, None, None, None).expect("a valid application");
    let mut details = ApplicationDetails::new(application);
    details.data_access = Some(trail_application::ApplicationDataAccess::Documents);
    details.distribution = Some(trail_application::ApplicationDistribution::AdHoc);
    details.push_unavailable_reason = Some("push_requires_simulator".into());
    let older = to_json(&application_details(&details, "c", ProtocolVersion { major: 0, minor: 9 }));
    assert!(older.get("pushUnavailableReason").is_none());
    let wire = to_json(&application_details(&details, "c", ProtocolVersion::CURRENT));
    assert_eq!(wire["pushUnavailableReason"], "push_requires_simulator");
    assert_eq!(wire["dataAccess"], "documents");
    assert_eq!(wire["distribution"], "adHoc");
}

fn device(namespace: DeviceNamespace, native: &str) -> DeviceDescriptor {
    let mut init =
        DeviceDescriptorInit::new(id(namespace, native), native, "iOS 27.2", DeviceObservedState::Started, 1);
    if namespace == DeviceNamespace::IosDevice {
        init.physical_connection = Some(
            trail_device::PhysicalDeviceConnection::new(
                vec![trail_device::DeviceTransport::Usb],
                trail_device::DeviceTransport::Usb,
                "iPhone17,1",
                None,
                None,
            )
            .expect("a valid connection"),
        );
    }
    DeviceDescriptor::new(init).expect("a valid descriptor")
}

#[test]
fn the_device_list_carries_the_reader_of_a_device_with_a_session() {
    let with = device(DeviceNamespace::IosSimulator, "with-session");
    let without = device(DeviceNamespace::IosSimulator, "without-session");
    let readers = HashMap::from([(
        with.device_id.clone(),
        trail_runtime::ScreenReaderState::new(true, trail_runtime::ScreenReaderKind::VoiceOver),
    )]);
    let snapshot = DeviceDiscoverySnapshot::new(vec![with, without], Vec::new());
    let context = DeviceListContext { screen_readers: Some(&readers), holders: None, stopping: None, usage: None };
    let list = to_json(&device_list(&snapshot, &context, "c", ProtocolVersion::CURRENT).expect("a list"));
    for entry in list["devices"].as_array().expect("devices") {
        let reader = entry.get("screenReader");
        match entry["deviceId"].as_str() {
            Some("ios-simulator:with-session") => {
                assert_eq!(reader, Some(&json!({"enabled": true, "reader": "voiceOver"})));
            }
            _ => assert_eq!(reader, None),
        }
        assert_eq!(entry["usage"]["state"], "free");
        assert_eq!(entry["usage"]["requested"], false);
        assert_eq!(entry["usage"]["clients"], json!([]));
    }
}

#[test]
fn readiness_keeps_not_configured_and_probe_order() {
    let setup = HostPlatformSetup::new(
        "android-emulator",
        DevicePlatform::Android,
        HostPlatformSetupReason::AndroidSdkNotFound,
    );
    let report = HostReadinessReport::new(
        vec![
            HostReadinessProbe::not_configured(&setup).expect("a probe"),
            HostReadinessProbe::new(trail_device::HostReadinessProbeInit::new(
                "ios-simulator",
                DevicePlatform::Ios,
                trail_device::HostReadinessStatus::Ready,
                1,
            ))
            .expect("a probe"),
        ],
        Vec::new(),
    );
    let wire = to_json(&host_readiness(&report, "c", ProtocolVersion::CURRENT));
    assert_eq!(wire["probes"][0]["status"], "ready");
    assert_eq!(wire["probes"][1]["status"], "notConfigured");
    assert_eq!(wire["configurationRequired"], false);
    assert_eq!(wire["canUseTrail"], true);
}

fn pairing(state: PhysicalDevicePairingState) -> PhysicalDevicePairing {
    PhysicalDevicePairing {
        id: "p1".to_owned(),
        platform: DevicePlatform::Android,
        method: PhysicalDevicePairingMethod::Qr,
        state,
        device_id: None,
        diagnostic: None,
        started_at: OffsetDateTime::from_unix_timestamp(1_800_000_000).expect("a valid date"),
        expires_at: OffsetDateTime::from_unix_timestamp(1_800_000_120).expect("a valid date"),
    }
}

#[test]
fn the_pairing_code_stays_behind_its_wrapper() {
    let request = physical_device_pairing_request(&from_json(json!({
        "platform": "android", "method": "code", "code": "347291", "address": "192.0.2.2:40000",
    })));
    assert_eq!(request.address.as_deref(), Some("192.0.2.2:40000"));
    assert!(!format!("{request:?}").contains("347291"));
}

#[test]
fn a_pairing_attempt_maps_in_milliseconds() {
    let mut attempt = pairing(PhysicalDevicePairingState::PairedNotConnected);
    attempt.method = PhysicalDevicePairingMethod::Code;
    attempt.device_id = Some(id(DeviceNamespace::AndroidDevice, "TESTSERIAL01"));
    attempt.diagnostic =
        Some(PhysicalDevicePairingDiagnostic::ConnectionAddressNeeded.diagnostic("give the address", Vec::new()));
    let wire = to_json(&physical_device_pairing(&attempt));
    assert_eq!(wire["platform"], "android");
    assert_eq!(wire["method"], "code");
    assert_eq!(wire["state"], "pairedNotConnected");
    assert_eq!(wire["deviceId"], "android-device:TESTSERIAL01");
    assert_eq!(wire["diagnostic"]["code"], "wireless_connection_address_needed");
    assert_eq!(wire["startedAtMilliseconds"], 1_800_000_000_000_i64);
    assert_eq!(wire["expiresAtMilliseconds"], 1_800_000_120_000_i64);
}

#[test]
fn only_the_pairing_ticket_carries_the_qr_payload() {
    let payload = "WIFI:T:ADB;S:trail-1;P:abcdef123456;;";
    let ticket =
        PhysicalDevicePairingTicket::new(pairing(PhysicalDevicePairingState::WaitingForScan), Some(payload.to_owned()));
    let wire = to_json(&physical_device_pairing_ticket(&ticket, "c1", ProtocolVersion::CURRENT));
    assert_eq!(wire["qrPayload"], payload);
    let list = to_json(&physical_device_pairings(
        &[pairing(PhysicalDevicePairingState::WaitingForScan), pairing(PhysicalDevicePairingState::Failed)],
        "observation",
        ProtocolVersion::CURRENT,
    ))
    .to_string();
    assert!(list.contains("waitingForScan"));
    for forbidden in ["qrPayload", "abcdef123456", "WIFI:", "\"code\""] {
        assert!(!list.contains(forbidden), "{forbidden}");
    }
}

#[test]
fn a_pairing_connection_names_the_device_only_when_known() {
    let device = id(DeviceNamespace::AndroidDevice, "TESTSERIAL01");
    let known = to_json(&physical_device_connection_response(Some(&device), "c", ProtocolVersion::CURRENT));
    assert_eq!(known["deviceId"], "android-device:TESTSERIAL01");
    let unknown = to_json(&physical_device_connection_response(None, "c", ProtocolVersion::CURRENT));
    assert!(unknown.get("deviceId").is_none());
}

fn fold_request(extra: Value) -> trail_api::DeviceFoldChangeRequest {
    let mut body = json!({
        "deviceId": "ios-simulator:duo", "clientKind": "cli", "clientInstanceId": "cli-1",
    });
    if let (Some(body), Value::Object(extra)) = (body.as_object_mut(), extra) {
        body.extend(extra);
    }
    from_json(body)
}

#[test]
fn a_fold_change_names_exactly_one_of_posture_pose_or_angle() {
    use trail_device::{DeviceFoldChangeRequest, DeviceFoldTarget};
    use trail_runtime::DevicePosture;
    let posture = device_fold_change_request(&fold_request(json!({"posture": "unfolded"}))).expect("a posture");
    assert_eq!(posture.target, DeviceFoldTarget::Posture(DevicePosture::Unfolded));
    assert_eq!(posture.sweep_milliseconds, DeviceFoldChangeRequest::DEFAULT_SWEEP_MILLISECONDS);
    let angle = device_fold_change_request(&fold_request(json!({"angleDegrees": 95.0, "sweepMilliseconds": 0})))
        .expect("an angle");
    assert_eq!(angle.target, DeviceFoldTarget::Angle(95.0));
    assert_eq!(angle.sweep_milliseconds, 0);
    for (name, pose) in [
        ("closed", DevicePose::Closed),
        ("tent", DevicePose::Tent),
        ("laptop", DevicePose::Laptop),
        ("book", DevicePose::Book),
        ("open", DevicePose::Open),
    ] {
        let request = device_fold_change_request(&fold_request(json!({ "pose": name }))).expect("a pose");
        assert_eq!(request.target, DeviceFoldTarget::Pose(pose));
    }
    for invalid in [
        json!({}),
        json!({"posture": "folded", "angleDegrees": 10.0}),
        json!({"posture": "folded", "pose": "tent"}),
        json!({"pose": "book", "orientation": "faceUp"}),
    ] {
        assert!(device_fold_change_request(&fold_request(invalid)).is_err());
    }
}

fn scroll(extra: Value) -> TrailResult<trail_runtime::ScrollRequest> {
    let mut body = json!({
        "deviceId": "ios-simulator:scroll-wire", "clientKind": "test",
        "clientInstanceId": "daemon-scroll-tests",
    });
    if let (Some(body), Value::Object(extra)) = (body.as_object_mut(), extra) {
        body.extend(extra);
    }
    scroll_request(&from_json(body))
}

#[test]
fn a_scroll_request_takes_the_runtime_defaults_and_maps_its_fields() {
    use trail_runtime::{ElementWaitUntil, ScrollDirection, ScrollRequest};
    let plain = scroll(json!({})).expect("defaults");
    assert!(plain.application_id.is_none() && plain.until.is_none() && plain.within.is_none());
    assert_eq!(plain.direction, ScrollDirection::Auto);
    assert_eq!(plain.max_swipes, ScrollRequest::DEFAULT_MAX_SWIPES);
    assert_eq!(plain.timeout_milliseconds, ScrollRequest::DEFAULT_TIMEOUT_MILLISECONDS);
    let full = scroll(json!({
        "applicationId": "com.example.app",
        "until": {"query": {"value": "Pay", "role": "button"}, "until": "hasText", "text": "Pay 10"},
        "direction": "up",
        "within": {"accessibilityIdentifier": "list"},
        "maxSwipes": 4,
        "timeoutMs": 2500,
    }))
    .expect("a full request");
    let until = full.until.expect("until");
    assert_eq!(until.until, ElementWaitUntil::HasText);
    assert_eq!(until.text.as_deref(), Some("Pay 10"));
    assert_eq!(until.query.value.as_deref(), Some("Pay"));
    assert_eq!(full.direction, ScrollDirection::Up);
    assert_eq!(full.max_swipes, 4);
    assert_eq!(full.timeout_milliseconds, 2500);
    assert!(scroll(json!({"until": {"query": {"value": "Loading"}, "until": "disappears"}})).is_err());
}

#[test]
fn a_scroll_response_carries_the_outcome_and_the_target_as_last_seen() {
    let device = id(DeviceNamespace::IosSimulator, "scroll-wire");
    let result = trail_runtime::ScrollResult {
        application_id: "com.example.app".to_owned(),
        outcome: trail_runtime::ScrollOutcome {
            swipes: 3,
            direction: trail_runtime::ScrollDirection::Down,
            container_id: Some("node-7".to_owned()),
            reached_end: true,
        },
        element: Some(trail_runtime::ElementWaitOutcome {
            until: trail_runtime::ElementWaitUntil::Actionable,
            satisfied: false,
            state: trail_runtime::ElementWaitState::Offscreen,
            matched_by: Some(trail_runtime::ElementMatchKind::Exact),
            text_matched_by: None,
            candidate_count: 1,
            element: None,
            covered_by: None,
            system_owner: None,
        }),
        terminal_snapshot: None,
        screen_reader: None,
    };
    let wire = to_json(
        &scroll_response(&result, &device, "corr-scroll", ProtocolVersion::CURRENT, from_json(json!("agent")))
            .expect("a response"),
    );
    assert_eq!(wire["deviceId"], device.as_str());
    assert_eq!(wire["applicationId"], "com.example.app");
    assert_eq!(wire["scroll"], json!({"swipes": 3, "direction": "down", "containerId": "node-7", "reachedEnd": true}));
    assert_eq!(wire["element"]["state"], "offscreen");
    assert_eq!(wire["element"]["satisfied"], false);
    assert!(wire.get("terminalSnapshot").is_none());
    assert_eq!(wire["metadata"]["correlationId"], "corr-scroll");
}

#[test]
fn the_device_list_carries_usage_and_each_clients_activity() {
    let phone = device(DeviceNamespace::IosDevice, "00008150-001A2B3C4D5E6F70");
    let client = |instance: &str, active| DeviceUsageClient {
        author: trail_runtime::ScreenTouchAuthor {
            kind: SessionClientKind::Cli,
            instance_id: instance.to_owned(),
            name: Some("trail".to_owned()),
        },
        active,
    };
    let mut usage_state = trail_runtime::DeviceUsage::new(trail_runtime::DeviceUsageState::Failed, true);
    usage_state.active_operations = 1;
    usage_state.failure_code = Some(TrailErrorCode::DeviceNotReady);
    let usage = HashMap::from([(
        phone.device_id.clone(),
        DeviceUsageProjection { usage: usage_state, clients: vec![client("finished", false), client("running", true)] },
    )]);
    let context = DeviceListContext { screen_readers: None, holders: None, stopping: None, usage: Some(&usage) };
    let snapshot = DeviceDiscoverySnapshot::new(vec![phone], Vec::new());
    let list = to_json(&device_list(&snapshot, &context, "c", ProtocolVersion::CURRENT).expect("a list"));
    let entry = &list["devices"][0];
    assert_eq!(entry["displayState"], "failed");
    assert_eq!(entry["usage"]["state"], "failed");
    assert_eq!(entry["usage"]["requested"], true);
    assert_eq!(entry["usage"]["activeOperations"], 1);
    assert_eq!(entry["usage"]["failureCode"], "device_not_ready");
    let clients = entry["usage"]["clients"].as_array().expect("clients");
    assert_eq!(clients[0]["instanceId"], "finished");
    assert_eq!(clients[0]["active"], false);
    assert_eq!(clients[0]["name"], "trail");
    assert_eq!(clients[1]["active"], true);
}

#[test]
fn a_batch_answers_one_line_per_step_and_details_only_where_a_step_has_one() {
    use std::time::{Duration, UNIX_EPOCH};
    use trail_session::{ActionPlanResult, ActionPlanResultVerdict, ActionPlanStepResult, ActionPlanStepResultVerdict};
    let step = |index, verdict, effect_uncertain| ActionPlanStepResult {
        index,
        tool: "tap".to_owned(),
        title: None,
        summary: "tap Pay".to_owned(),
        verdict,
        code: None,
        message: None,
        duration_milliseconds: Some(12),
        effect_uncertain,
        note: None,
        detail: None,
        screen: None,
    };
    let source = ActionPlanResult {
        verdict: ActionPlanResultVerdict::Failed,
        started_at: UNIX_EPOCH + Duration::from_secs(1_800_000_000),
        finished_at: None,
        stopped_at: Some(1),
        steps: vec![
            step(0, ActionPlanStepResultVerdict::Passed, false),
            step(1, ActionPlanStepResultVerdict::Failed, true),
        ],
        synchronization: None,
    };
    let device = id(DeviceNamespace::IosSimulator, "batch");
    let detail =
        to_json(&action_batch_detail(&source, "b1", &device, "c", ProtocolVersion::CURRENT).expect("a detail"));
    assert_eq!(detail["steps"], json!([]));
    let result = &detail["result"];
    assert_eq!(result["batchId"], "b1");
    assert_eq!(result["verdict"], "failed");
    assert_eq!(result["startedAt"], "2027-01-15T08:00:00Z");
    assert_eq!(result["stoppedAt"], 1);
    assert!(result.get("finishedAt").is_none());
    assert_eq!(result["steps"][0]["durationMilliseconds"], 12);
    assert!(result["steps"][0].get("effectUncertain").is_none());
    assert_eq!(result["steps"][1]["verdict"], "failed");
    assert_eq!(result["steps"][1]["effectUncertain"], true);
}

#[test]
fn a_rotation_lock_carries_its_turns_only_while_locked() {
    let reading = |automatic, changed_by_trail, locked_turns| {
        let observation = trail_device::DeviceRotationLockObservation {
            device_id: id(DeviceNamespace::AndroidDevice, "TESTSERIAL01"),
            session_id: "session-1".to_owned(),
            generation: 1,
            state: trail_device::DeviceRotationLock { automatic, changed_by_trail, locked_turns },
        };
        to_json(&device_rotation_lock(&observation, "c", ProtocolVersion::CURRENT).expect("a reading"))
    };
    assert_eq!(reading(true, false, None)["state"].get("lockedTurns"), None);
    let locked = reading(false, true, Some(2));
    assert_eq!(locked["state"], json!({ "automatic": false, "changedByTrail": true, "lockedTurns": 2 }));
}

#[test]
fn a_device_with_no_use_projection_lists_as_free() {
    let simulator = device(DeviceNamespace::IosSimulator, "use-sim");
    let snapshot = DeviceDiscoverySnapshot::new(vec![simulator], Vec::new());
    let list =
        to_json(&device_list(&snapshot, &DeviceListContext::default(), "c", ProtocolVersion::CURRENT).expect("a list"));
    let usage = &list["devices"][0]["usage"];
    assert_eq!(usage["state"], "free");
    assert_eq!(usage["requested"], false);
    assert_eq!(usage["clients"], json!([]));
}

#[test]
fn a_disconnected_physical_device_last_on_wifi_being_reconnected_is_reconnecting() {
    let mut init = DeviceDescriptorInit::new(
        id(DeviceNamespace::IosDevice, "00008150-001A2B3C4D5E6F70"),
        "Unplugged iPhone",
        "iOS 27.1",
        DeviceObservedState::Unavailable,
        1,
    );
    init.diagnostic = Some(trail_device::PhysicalDeviceDiagnostic::DeviceDisconnected.diagnostic());
    init.presence = Some(trail_device::DevicePresence::Disconnected);
    init.is_known = true;
    init.last_seen_milliseconds = Some(1_795_400_000_000);
    init.last_transport = Some(trail_device::DeviceTransport::Network);
    let phone = DeviceDescriptor::new(init).expect("a valid descriptor");
    let usage = HashMap::from([(
        phone.device_id.clone(),
        DeviceUsageProjection {
            usage: trail_runtime::DeviceUsage::new(trail_runtime::DeviceUsageState::Reconnecting, true),
            clients: Vec::new(),
        },
    )]);
    let context = DeviceListContext { usage: Some(&usage), ..DeviceListContext::default() };
    let snapshot = DeviceDiscoverySnapshot::new(vec![phone], Vec::new());
    let list = to_json(&device_list(&snapshot, &context, "c", ProtocolVersion::CURRENT).expect("a list"));
    assert_eq!(list["devices"][0]["displayState"], "reconnecting");
}

#[test]
fn the_use_and_release_responses_carry_the_device_usage_and_released_flag() {
    let phone = id(DeviceNamespace::IosDevice, "00008150-001A2B3C4D5E6F70");
    let projection = DeviceUsageProjection {
        usage: trail_runtime::DeviceUsage::new(trail_runtime::DeviceUsageState::InUse, true),
        clients: Vec::new(),
    };

    let used = to_json(&device_use(&phone, &projection, "c", ProtocolVersion::CURRENT));
    assert_eq!(used["deviceId"], phone.as_str());
    assert_eq!(used["usage"]["state"], "inUse");
    assert_eq!(used["usage"]["requested"], true);

    let released = to_json(&device_use_release(&phone, false, "c", ProtocolVersion::CURRENT));
    assert_eq!(released["deviceId"], phone.as_str());
    assert_eq!(released["released"], false);
}

#[test]
fn a_visual_only_wait_maps_its_policy_baseline_and_result_without_semantic_evidence() {
    use trail_runtime::{
        PlatformVisualSample, ScreenPixelSize, ScreenStreamEpoch, SynchronizationMode, SynchronizationResult,
        SynchronizationSignal, SynchronizationTerminal, SynchronizationTiming, VisualObservation,
        visual_observation_limits,
    };
    let device_id = id(DeviceNamespace::IosSimulator, "daemon-visual-device");
    let fingerprint = "b".repeat(64);
    let wire = from_json(json!({
        "deviceId": device_id.as_str(),
        "clientKind": "test",
        "clientInstanceId": "daemon-visual-tests",
        "policy": {
            "mode": "settled",
            "signal": "visual",
            "timeoutMilliseconds": 500,
            "pollIntervalMilliseconds": 10,
            "quietWindowMilliseconds": 20,
            "visualDifferenceThresholdPermille": 37
        },
        "visualBaseline": {
            "deviceId": device_id.as_str(),
            "sessionId": "session-r5",
            "generation": 3,
            "mutationSequence": 8,
            "epoch": 2,
            "sequence": 4,
            "fingerprint": fingerprint
        }
    }));

    let request = synchronization_wait_request(&wire).expect("a wait");
    assert_eq!(request.application_id, None);
    assert_eq!(request.policy.signal, SynchronizationSignal::Visual);
    assert_eq!(request.policy.visual_difference_threshold_permille, 37);
    assert!(request.baseline.is_none());
    assert_eq!(request.visual_baseline.as_ref().map(|baseline| baseline.sequence), Some(4));

    let geometry = ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, 320.0, 640.0).unwrap(),
        Some(ScreenPixelSize::new(320, 640).unwrap()),
        1.0,
        None,
        None,
        None,
    )
    .unwrap();
    let sample = PlatformVisualSample::new(
        ScreenStreamEpoch::new(2).unwrap(),
        5,
        100,
        geometry,
        vec![0xCC; visual_observation_limits::SAMPLE_BYTE_COUNT],
    )
    .unwrap();
    let mut result = SynchronizationResult::new(
        SynchronizationMode::Settled,
        SynchronizationTerminal::Settled,
        SynchronizationTiming {
            first_change_nanoseconds: Some(100),
            settle_nanoseconds: Some(300),
            total_nanoseconds: 300,
        },
    );
    result.signal = SynchronizationSignal::Visual;
    result.changed = true;
    result.observation_count = 3;
    result.visual_baseline = request.visual_baseline.clone();
    result.terminal_visual_observation = Some(VisualObservation::new(sample, device_id, "session-r5", 3, 9));

    let response = to_json(
        &synchronization_wait_response(
            &result,
            "corr-visual",
            ProtocolVersion::CURRENT,
            trail_api::PerceptionProjection::Canonical,
        )
        .expect("a response"),
    );
    assert_eq!(response["result"]["signal"], "visual");
    assert!(response["result"].get("baseline").is_none());
    assert!(response["result"].get("terminalSnapshot").is_none());
    assert_eq!(response["result"]["visualBaseline"]["fingerprint"], fingerprint);
    assert_eq!(response["result"]["terminalVisualObservation"]["sequence"], 5);
}

#[test]
fn an_interrupted_settle_maps_without_evidence_and_a_settled_one_still_needs_it() {
    use trail_runtime::{SynchronizationMode, SynchronizationResult, SynchronizationTerminal, SynchronizationTiming};
    let timing =
        SynchronizationTiming { first_change_nanoseconds: None, settle_nanoseconds: None, total_nanoseconds: 10 };
    let respond = |result: &SynchronizationResult| {
        synchronization_wait_response(
            result,
            "corr-interrupted",
            ProtocolVersion::CURRENT,
            trail_api::PerceptionProjection::Canonical,
        )
    };

    // The action happened and nothing was observed: the generation retired after dispatch.
    let mut interrupted =
        SynchronizationResult::new(SynchronizationMode::Settled, SynchronizationTerminal::Failed, timing);
    interrupted.failure_code = Some(TrailErrorCode::SessionStale);
    let response = to_json(&respond(&interrupted).expect("a response"));
    assert_eq!(response["result"]["terminal"], "failed");
    assert!(response["result"].get("baseline").is_none());
    assert!(response["result"].get("terminalSnapshot").is_none());

    // The guarantee for a result that claims to have settled stays.
    let mut unproven =
        SynchronizationResult::new(SynchronizationMode::Settled, SynchronizationTerminal::Settled, timing);
    unproven.changed = true;
    unproven.observation_count = 2;
    assert!(respond(&unproven).is_err());
}

#[test]
fn whether_a_touch_reaches_the_reader_crosses_the_wire_and_stays_absent_when_unknown() {
    let mut state = trail_runtime::ScreenReaderState::new(true, trail_runtime::ScreenReaderKind::VoiceOver);
    let plain = to_json(&screen_reader_state(&state));
    assert!(plain.get("touchReachesReader").is_none());

    state.touch_reaches_reader = Some(false);
    let bypassed = to_json(&screen_reader_state(&state));
    assert_eq!(bypassed["touchReachesReader"], false);
    assert_eq!(bypassed["enabled"], true);
}

#[test]
fn a_pose_can_be_held_another_way_and_without_it_keeps_its_own() {
    use trail_runtime::DevicePhysicalOrientation;
    let held = device_fold_change_request(&fold_request(json!({"pose": "book", "orientation": "landscapeLeft"})))
        .expect("a held pose");
    assert_eq!(held.orientation, Some(DevicePhysicalOrientation::LandscapeLeft));
    let own = device_fold_change_request(&fold_request(json!({"pose": "book"}))).expect("a pose");
    assert_eq!(own.orientation, DevicePose::Book.preset().orientation);
}

#[test]
fn screen_info_carries_the_display_and_a_fold_receipt_carries_both_states() {
    use trail_device::{DeviceFoldReceipt, DeviceFoldState};
    use trail_runtime::{DevicePhysicalOrientation, DevicePosture, ScreenDisplay, ScreenInfo, ScreenPixelSize};
    let device_id = id(DeviceNamespace::IosSimulator, "duo");
    let display =
        ScreenDisplay::new(3, 2, Some(DevicePosture::Unfolded), ScreenPixelSize::new(2006, 2852).unwrap(), 1).unwrap();
    let geometry = ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, 2852.0 / 3.0, 2006.0 / 3.0).unwrap(),
        Some(ScreenPixelSize::new(2852, 2006).unwrap()),
        3.0,
        None,
        Some(display),
        None,
    )
    .unwrap();
    let info = ScreenInfo::new(device_id.clone(), geometry, "session-1", 1, 1).unwrap();
    let wire = to_json(&screen_info(&info, "corr-1", ProtocolVersion::CURRENT).expect("screen info"));
    let display = &wire["geometry"]["display"];
    assert_eq!(display["identifier"], 3);
    assert_eq!(display["posture"], "unfolded");
    assert_eq!(display["contentRotation"], 1);
    assert_eq!(display["nativePixelSize"]["width"], 2006);

    let poses = [DevicePose::Closed, DevicePose::Laptop, DevicePose::Book, DevicePose::Open];
    let receipt = DeviceFoldReceipt {
        device_id: device_id.clone(),
        session_id: "session-1".to_owned(),
        generation: 1,
        sequence: 1,
        before: DeviceFoldState::new(DevicePosture::Folded, None, 1, 2, None, &poses).unwrap(),
        after: DeviceFoldState::new(
            DevicePosture::Unfolded,
            Some(110.0),
            3,
            2,
            Some(DevicePhysicalOrientation::LandscapeLeft),
            &poses,
        )
        .unwrap(),
        duration_nanoseconds: 2_000_000,
    };
    let wire = to_json(&device_fold_change(&receipt, "corr-1", ProtocolVersion::CURRENT).expect("a receipt"));
    assert_eq!(wire["before"]["posture"], "folded");
    assert!(wire["before"].get("hingeAngleDegrees").is_none());
    assert_eq!(wire["after"]["posture"], "unfolded");
    assert_eq!(wire["after"]["hingeAngleDegrees"].as_f64(), Some(110.0));
    assert_eq!(wire["after"]["orientation"], "landscapeLeft");
    assert_eq!(wire["durationMilliseconds"], 2);
}

#[test]
fn only_the_scenario_steps_own_timeout_can_extend_a_wait() {
    use trail_session::ActionPlanStepCall;
    use trail_workspace::ScenarioParser;

    let client = ActionPlanClient { device_id: "ios:one", kind: trail_api::ClientKind::Test, instance_id: "one" };
    let plan = |step: &str| {
        let source = format!("name: Readiness\napp: com.example.app\nsteps:\n  - {step}\n");
        let scenario = ScenarioParser::parse(&source).unwrap();
        scenario_plan(&scenario, &Default::default(), client)
    };
    for tool in ["wait_for_element", "assert_element"] {
        for (options, expected) in
            [("", 10_000), ("\n    timeout: 1ms", 1), ("\n    timeout: 90s", 90_000), ("\n    timeout: 300s", 300_000)]
        {
            let plan = plan(&format!("{tool}: {{ query: Done, until: appears }}{options}")).unwrap();
            let request = match &plan.steps[0].call {
                ActionPlanStepCall::Wait(request) | ActionPlanStepCall::AssertElement(request) => request,
                other => panic!("unexpected step: {other:?}"),
            };
            assert_eq!(request.policy.timeout_milliseconds, expected);
        }
        let step = format!("{tool}: {{ query: Done, until: appears, timeoutMilliseconds: 90000 }}\n    timeout: 90s");
        assert_eq!(plan(&step).unwrap_err().code, TrailErrorCode::InvalidArgument);
    }
    let settled = plan("wait_for_settled: {}\n    timeout: 300s").unwrap();
    let ActionPlanStepCall::Wait(request) = &settled.steps[0].call else { panic!("expected a wait") };
    assert_eq!(request.policy.timeout_milliseconds, 300_000);
}

#[test]
fn a_batch_refuses_a_step_over_sixty_seconds_before_execution() {
    let batch = |timeout: &str| {
        from_json(json!({
            "deviceId": "ios:one", "clientKind": "test", "clientInstanceId": "one",
            "batchId": "00000000-0000-4000-8000-000000000001",
            "steps": [{"tap": {"query": "Save"}, "timeout": timeout}]
        }))
    };
    assert_eq!(validate_action_batch(&batch("60s")).unwrap().plan.steps[0].timeout_milliseconds, Some(60_000));
    let error = validate_action_batch(&batch("61s")).unwrap_err();
    assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    assert_eq!(error.detail_value("field"), Some("timeout"));
    assert!(error.message.contains("timeout is a duration from 1ms to 60s"));
}

#[test]
fn standalone_synchronization_still_refuses_more_than_sixty_seconds() {
    let request = from_json(json!({
        "deviceId": "ios:one", "clientKind": "test", "clientInstanceId": "one",
        "applicationId": "com.example.app",
        "policy": {
            "mode": "settled", "timeoutMilliseconds": 60001,
            "pollIntervalMilliseconds": 100, "quietWindowMilliseconds": 300
        }
    }));
    let error = synchronization_wait_request(&request).unwrap_err();
    assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    assert_eq!(error.message, "Synchronization timeout must be in 1...60000 milliseconds.");
}
