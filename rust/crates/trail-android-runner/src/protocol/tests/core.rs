use serde_json::Value;
use trail_runtime::{
    ElementTarget, ElementTargetSelectors, InputDuration, InputKey, NormalizedPoint, PerceptionRequest, PerformedTouch,
    PerformedTouchPoint, PhysicalInputAction, PlatformElementInputAction, PlatformInputAction,
    PlatformInputActionRequest, PlatformPerceptionObservation, ScreenCornerRadii, ScreenGeometry, ScreenPixelSize,
    ScreenTouchKind, perception_limits,
};

use super::*;
use crate::artifact::AndroidRunnerArtifactIdentities;
use crate::protocol::*;

#[test]
fn canonical_identity_and_authentication_vector() {
    let expectation = expectation_for(emulator());
    let valid = claims(&expectation);
    let slashed = AndroidRunnerHandshakeClaims { nonce: "nonce/with/slash=".into(), ..valid.clone() };

    assert_eq!(AndroidRunnerHandshakeExpectation::PRODUCT, "app.vivaz.trail.runner");
    assert_eq!(AndroidRunnerHandshakeExpectation::PLATFORM, "android-emulator");
    assert_eq!(Protocol::VERSION, AndroidRunnerProtocolVersion { major: 0, minor: 2 });
    let approved = AndroidRunnerArtifactIdentities::approved();
    assert_eq!(approved.protocol_major, i64::from(Protocol::VERSION.major));
    assert_eq!(approved.protocol_minor, i64::from(Protocol::VERSION.minor));
    assert_eq!(
        Protocol::authentication(&valid, &secret()).expect("signed"),
        "59uel/queqovo5E/c5ZKXXKXyLUKaThyLc5NFENg5A0="
    );
    assert_eq!(
        Protocol::authentication(&slashed, &secret()).expect("signed"),
        "WzDLd3cvr7VlaTCKTqTd66qSZci2QgTV9GfMJ5jjfyc="
    );
}

#[test]
fn journal_batch_without_its_monotonic_sample_is_refused() {
    let body = br#"{"version":{"major":0,"minor":2},"type":"runner.screen-reader.events-result","requestID":"r1",
        "payload":{"runnerInstanceID":"runner-1","entries":[],"next":0}}"#;
    assert_eq!(protocol_error(Protocol::screen_reader_events(body, "r1", "runner-1")), ProtocolError::MalformedFrame);
}

fn handshake_with(
    claims: &AndroidRunnerHandshakeClaims,
    signing_secret: &[u8],
    version: AndroidRunnerProtocolVersion,
    request_id: Option<&str>,
) -> Vec<u8> {
    let authentication = Protocol::authentication(claims, signing_secret).expect("signed");
    Protocol::encode(
        &AndroidRunnerEnvelope {
            version,
            kind: message_type::HANDSHAKE.to_owned(),
            request_id: request_id.map(str::to_owned),
            payload: AndroidRunnerHandshakePayload { claims: claims.clone(), authentication },
        },
        Protocol::MAXIMUM_CONTROL_FRAME_SIZE,
    )
    .expect("encodable")
}

fn handshake(claims: &AndroidRunnerHandshakeClaims) -> Vec<u8> {
    handshake_with(claims, &secret(), Protocol::VERSION, None)
}

#[test]
fn accepts_an_exact_handshake() {
    let expectation = expectation_for(emulator());
    let validated =
        Protocol::validate_handshake(&handshake(&claims(&expectation)), &expectation, &secret()).expect("accepted");
    assert_eq!(validated.runner_instance_id, "runner-1");
    assert_eq!(validated.generation_token, expectation.generation_token);
}

#[test]
fn accepted_proof_is_a_fixed_vector_bound_to_challenge_instance_and_nonce() {
    let expectation = expectation_for(emulator());
    let proof = Protocol::accepted_proof(CHALLENGE, "runner-1", "nonce-1", &secret()).expect("proof");
    assert_eq!(proof, "Zk8IP2WF5OmD6TN686XOFzpsvxwV4MUAXvyfX8UWT08=");
    let other =
        Protocol::accepted_proof("other-challenge-bytes-0123456789", "runner-1", "nonce-1", &secret()).expect("proof");
    assert_ne!(other, proof);

    let validated =
        Protocol::validate_handshake(&handshake(&claims(&expectation)), &expectation, &secret()).expect("accepted");
    let body = Protocol::accepted_body(&validated, &expectation, &secret()).expect("body");
    let envelope: AndroidRunnerEnvelope<AndroidRunnerAcceptedPayload> = serde_json::from_slice(&body).expect("decodes");
    assert_eq!(envelope.kind, message_type::ACCEPTED);
    assert_eq!(envelope.request_id, None);
    assert_eq!(envelope.payload.proof, proof);
}

#[test]
fn refuses_a_short_challenge() {
    let expectation = expectation_for(emulator());
    let short = AndroidRunnerHandshakeClaims { runner_challenge: "c2hvcnQ=".into(), ..claims(&expectation) };
    assert_eq!(protocol_error(Protocol::authentication(&short, &secret())), ProtocolError::MalformedFrame);
}

#[test]
fn a_physical_device_authenticates_with_the_same_apk() {
    let device = DeviceId::new(DeviceNamespace::AndroidDevice, "TESTSERIAL01").expect("device id");
    let expectation = expectation_for(device);
    let validated =
        Protocol::validate_handshake(&handshake(&claims(&expectation)), &expectation, &secret()).expect("accepted");
    assert_eq!(validated.generation_token.device_id.as_str(), "android-device:TESTSERIAL01");
}

#[test]
fn a_device_outside_android_is_refused_before_the_runner_starts() {
    let device = DeviceId::new(DeviceNamespace::IosDevice, "00008150-001A2B3C4D5E6F70").expect("device id");
    assert!(AndroidRunnerHandshakeExpectation::new("build-1", "generation-1", token(device), "nonce-1").is_err());
}

#[test]
fn rejects_every_signed_identity_mismatch() {
    type Change = fn(&mut AndroidRunnerHandshakeClaims);
    let cases: [(Change, &str); 12] = [
        (|c| c.product = "wrong.product".into(), "product"),
        (|c| c.platform = "wrong-platform".into(), "platform"),
        (|c| c.protocol_version = AndroidRunnerProtocolVersion { major: 2, minor: 0 }, "protocolVersion"),
        (|c| c.protocol_version = AndroidRunnerProtocolVersion { major: 0, minor: 3 }, "protocolVersion"),
        (|c| c.build_identity = "wrong-build".into(), "buildIdentity"),
        (|c| c.artifact_generation = "wrong-generation".into(), "artifactGeneration"),
        (|c| c.daemon_boot_id = "wrong-daemon-boot".into(), "daemonBootID"),
        (|c| c.device_id = "android-emulator:Wrong".into(), "deviceID"),
        (|c| c.boot_identity = "wrong-boot".into(), "bootIdentity"),
        (|c| c.session_id = "wrong-session".into(), "sessionID"),
        (|c| c.generation_ordinal += 1, "generationOrdinal"),
        (|c| c.nonce = "wrong-nonce".into(), "nonce"),
    ];
    let expectation = expectation_for(emulator());
    for (change, field) in cases {
        let mut changed = claims(&expectation);
        change(&mut changed);
        let result = Protocol::validate_handshake(&handshake(&changed), &expectation, &secret());
        match protocol_error(result) {
            ProtocolError::FieldMismatch { field: actual } => assert_eq!(actual, field),
            other => panic!("{field}: {other:?}"),
        }
    }
}

#[test]
fn authenticates_before_trusting_signed_values() {
    let expectation = expectation_for(emulator());
    let changed = AndroidRunnerHandshakeClaims { build_identity: "wrong-build".into(), ..claims(&expectation) };
    let body = handshake_with(&changed, &[0xEE; 32], Protocol::VERSION, None);
    assert_eq!(
        protocol_error(Protocol::validate_handshake(&body, &expectation, &secret())),
        ProtocolError::AuthenticationFailed
    );
}

#[test]
fn rejects_an_envelope_version_mismatch_and_a_handshake_request_id() {
    let expectation = expectation_for(emulator());
    let valid = claims(&expectation);
    let other_version = AndroidRunnerProtocolVersion { major: 0, minor: 3 };
    let wrong = handshake_with(&valid, &secret(), other_version, None);
    assert_eq!(
        protocol_error(Protocol::validate_handshake(&wrong, &expectation, &secret())),
        mismatch("envelope.version")
    );
    let correlated = handshake_with(&valid, &secret(), Protocol::VERSION, Some("not-allowed"));
    assert_eq!(
        protocol_error(Protocol::validate_handshake(&correlated, &expectation, &secret())),
        ProtocolError::RequestMismatch
    );
}

#[test]
fn correlates_lifecycle_messages_to_one_runner_instance() {
    let ping = Protocol::ping_body("ping-1").expect("ping");
    assert!(String::from_utf8_lossy(&ping).contains("runner.ping"));
    let pong = instance(message_type::PONG, "ping-1");
    Protocol::validate_pong(&pong, "ping-1", "runner-1").expect("pong");
    assert_eq!(protocol_error(Protocol::validate_pong(&pong, "ping-2", "runner-1")), ProtocolError::RequestMismatch);

    let shutdown = Protocol::shutdown_body("shutdown-1").expect("shutdown");
    assert!(String::from_utf8_lossy(&shutdown).contains("runner.shutdown"));
    let closing = instance(message_type::CLOSING, "shutdown-1");
    Protocol::validate_closing(&closing, "shutdown-1", "runner-1").expect("closing");
    assert_eq!(
        protocol_error(Protocol::validate_closing(&closing, "shutdown-1", "runner-2")),
        ProtocolError::RunnerInstanceMismatch
    );
}

#[test]
fn bounds_request_ids() {
    assert_eq!(protocol_error(Protocol::ping_body("")), ProtocolError::RequestMismatch);
    assert_eq!(protocol_error(Protocol::ping_body(&"x".repeat(129))), ProtocolError::RequestMismatch);
}

#[test]
fn bounds_handshake_inputs() {
    let expectation = expectation_for(emulator());
    let valid = claims(&expectation);
    assert_eq!(protocol_error(Protocol::authentication(&valid, &[0; 31])), ProtocolError::InvalidSecret);
    let oversized = AndroidRunnerHandshakeClaims { build_identity: "x".repeat(513), ..valid.clone() };
    assert_eq!(protocol_error(Protocol::authentication(&oversized, &secret())), ProtocolError::MalformedFrame);

    let missing_instance = body(
        message_type::HANDSHAKE,
        None,
        AndroidRunnerHandshakePayload {
            claims: AndroidRunnerHandshakeClaims { runner_instance_id: String::new(), ..valid.clone() },
            authentication: "A".repeat(44),
        },
    );
    assert_eq!(
        protocol_error(Protocol::validate_handshake(&missing_instance, &expectation, &secret())),
        ProtocolError::MalformedFrame
    );
    let zero = AndroidRunnerHandshakeClaims { generation_ordinal: 0, ..valid };
    assert_eq!(protocol_error(Protocol::authentication(&zero, &secret())), ProtocolError::MalformedFrame);
}

#[test]
fn validates_the_length_prefix_before_allocation() {
    let body = vec![0x41; 513];
    let frame = Protocol::frame(&body, Protocol::MAXIMUM_CONTROL_FRAME_SIZE).expect("frame");
    assert_eq!(frame[..4], [0, 0, 2, 1]);
    assert_eq!(frame[4..], body);
    let decode = |header: &[u8]| Protocol::decode_frame_length(header, Protocol::MAXIMUM_CONTROL_FRAME_SIZE);
    assert_eq!(decode(&frame[..4]), Ok(513));
    assert_eq!(decode(&[0, 0, 0, 0]), Err(ProtocolError::MalformedFrame));
    assert_eq!(decode(&[0, 0x10, 0, 1]), Err(ProtocolError::FrameTooLarge));
}

#[test]
fn perception_frames_are_bounded_apart_from_control() {
    let length = Protocol::MAXIMUM_CONTROL_FRAME_SIZE + 1;
    let frame = Protocol::frame(&vec![0x42; length], Protocol::MAXIMUM_PERCEPTION_FRAME_SIZE).expect("frame");
    let header = &frame[..4];
    assert_eq!(
        Protocol::decode_frame_length(header, Protocol::MAXIMUM_CONTROL_FRAME_SIZE),
        Err(ProtocolError::FrameTooLarge)
    );
    assert_eq!(Protocol::decode_frame_length(header, Protocol::MAXIMUM_PERCEPTION_FRAME_SIZE), Ok(length));
    let over = u32::try_from(Protocol::MAXIMUM_PERCEPTION_FRAME_SIZE + 1).expect("fits").to_be_bytes();
    assert_eq!(
        Protocol::decode_frame_length(&over, Protocol::MAXIMUM_PERCEPTION_FRAME_SIZE),
        Err(ProtocolError::FrameTooLarge)
    );
}

fn screen(geometry: AndroidRunnerScreenGeometryPayload) -> RunnerResult<ScreenGeometry> {
    let body = body(
        message_type::SCREEN,
        Some("screen-1"),
        AndroidRunnerScreenPayload { runner_instance_id: "runner-1".into(), geometry },
    );
    Protocol::screen_geometry(&body, "screen-1", "runner-1")
}

#[test]
fn surface_rotation_becomes_the_panels_content_rotation() {
    let decoded = |rotation: Option<i64>, width: i64, height: i64| {
        screen(AndroidRunnerScreenGeometryPayload {
            viewport_in_screen_points: rect(0.0, 0.0, width as f64, height as f64),
            pixel_size: Some(AndroidRunnerScreenPixelSizePayload { width, height }),
            scale: 1.0,
            orientation: if width > height { "landscape" } else { "portrait" }.into(),
            device_physical_orientation: Some("portrait".into()),
            surface_rotation: rotation,
            corner_radii: None,
        })
    };
    let landscape = |rotation| decoded(rotation, 2400, 1080);
    let native = ScreenPixelSize::new(1080, 2400).expect("size");
    let left = landscape(Some(1)).expect("geometry").display.expect("display");
    assert_eq!((left.panel_count, left.posture), (1, None));
    assert_eq!(left.native_pixel_size, native);
    assert_eq!(left.content_rotation, 3);
    let rotation = |result: RunnerResult<ScreenGeometry>| {
        result.expect("geometry").display.map(|display| display.content_rotation)
    };
    assert_eq!(rotation(landscape(Some(3))), Some(1));
    assert_eq!(rotation(decoded(Some(0), 1080, 2400)), Some(0));
    assert_eq!(rotation(decoded(Some(2), 1080, 2400)), Some(2));
    assert!(landscape(None).expect("geometry").display.is_none());
    assert_eq!(protocol_error(landscape(Some(4))), mismatch("geometry.surfaceRotation"));
}

#[test]
fn corner_radii_travel_in_the_geometry() {
    let decoded = |radii: Option<[f64; 4]>| {
        screen(AndroidRunnerScreenGeometryPayload {
            surface_rotation: Some(0),
            corner_radii: radii.map(|[top_left, top_right, bottom_right, bottom_left]| {
                AndroidRunnerScreenCornerRadiiPayload { top_left, top_right, bottom_right, bottom_left }
            }),
            ..geometry_payload()
        })
    };
    let radii = decoded(Some([95.0, 96.0, 97.0, 98.0])).expect("geometry").corner_radii;
    assert_eq!(radii, Some(ScreenCornerRadii::new(95.0, 96.0, 97.0, 98.0).expect("radii")));
    assert_eq!(decoded(None).expect("geometry").corner_radii, None);
    assert_eq!(protocol_error(decoded(Some([-1.0, 0.0, 0.0, 0.0]))), mismatch("geometry.cornerRadii"));
}

fn node(index: i64, parent: Option<i64>, role: &str, platform_role: &str) -> AndroidRunnerPerceptionNodePayload {
    AndroidRunnerPerceptionNodePayload {
        index,
        parent_index: parent,
        role: role.into(),
        platform_role: platform_role.into(),
        accessibility_identifier: None,
        label: None,
        title: None,
        value: None,
        placeholder: None,
        frame_in_screen_points: rect(0.0, 0.0, 1080.0, 2400.0),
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
    }
}

fn labeled(mut node: AndroidRunnerPerceptionNodePayload, label: &str) -> AndroidRunnerPerceptionNodePayload {
    node.label = Some(label.into());
    node
}

fn root() -> AndroidRunnerPerceptionNodePayload {
    node(0, None, "application", "android.app.Application")
}

const APP: &str = "com.example.app";

fn snapshot(nodes: Vec<AndroidRunnerPerceptionNodePayload>) -> AndroidRunnerPerceptionSnapshotPayload {
    AndroidRunnerPerceptionSnapshotPayload {
        runner_instance_id: "runner-1".into(),
        application_id: APP.into(),
        geometry: geometry_payload(),
        nodes,
        truncated: false,
        truncation_reason: None,
        keyboard_visible: false,
    }
}

fn observe(payload: AndroidRunnerPerceptionSnapshotPayload) -> RunnerResult<PlatformPerceptionObservation> {
    let body = sized_body(
        message_type::PERCEPTION_SNAPSHOT_RESULT,
        Some("perception-1"),
        payload,
        Protocol::MAXIMUM_PERCEPTION_FRAME_SIZE,
    );
    let request = PerceptionRequest::new(APP).expect("request");
    Protocol::perception_observation(&body, &request, "perception-1", "runner-1")
}

#[test]
fn projects_screen_and_perception_into_runtime_values() {
    let observed = screen(geometry_payload()).expect("geometry");
    assert_eq!(observed.pixel_size, Some(ScreenPixelSize::new(1080, 2400).expect("size")));
    let screen_request = Protocol::screen_body("screen-1").expect("request");
    assert!(String::from_utf8_lossy(&screen_request).contains(message_type::SCREEN_GET));

    let observation = observe(AndroidRunnerPerceptionSnapshotPayload {
        truncated: true,
        truncation_reason: Some("node_limit".into()),
        keyboard_visible: true,
        ..snapshot(vec![root(), labeled(node(1, Some(0), "button", "android.widget.Button"), "Continue")])
    })
    .expect("observation");
    assert_eq!(observation.application_id, APP);
    assert_eq!(observation.geometry, observed);
    let roles: Vec<_> = observation.nodes.iter().map(|node| node.role.as_str()).collect();
    assert_eq!(roles, ["application", "button"]);
    assert_eq!(observation.nodes[1].label.as_deref(), Some("Continue"));
    assert!(observation.truncated);
    assert_eq!(observation.truncation_reason.as_deref(), Some("node_limit"));
    assert_eq!(observation.keyboard_visible, Some(true));
    let request = Protocol::perception_body("perception-1", APP).expect("request");
    assert!(String::from_utf8_lossy(&request).contains(message_type::PERCEPTION_SNAPSHOT));
}

#[test]
fn perception_carries_heading_and_check_state() {
    let mut title = labeled(node(1, Some(0), "text", "android.widget.TextView"), "Settings");
    title.heading = Some(true);
    title.checkable = Some(false);
    let mut toggle = labeled(node(2, Some(0), "switch", "android.widget.Switch"), "Wi-Fi");
    toggle.heading = Some(false);
    toggle.checkable = Some(true);
    toggle.checked = Some(true);
    let observation = observe(snapshot(vec![root(), title.clone(), toggle])).expect("observation");
    assert_eq!(observation.nodes[0].heading, None);
    assert_eq!(observation.nodes[1].heading, Some(true));
    assert_eq!(observation.nodes[1].checked, None);
    assert_eq!(observation.nodes[2].checkable, Some(true));
    assert_eq!(observation.nodes[2].checked, Some(true));

    let mut orphan = node(2, Some(0), "text", "android.widget.TextView");
    orphan.checked = Some(false);
    protocol_error(observe(snapshot(vec![root(), title, orphan])));
}

#[test]
fn perception_carries_scroll_state() {
    let mut list = node(1, Some(0), "list", "androidx.recyclerview.widget.RecyclerView");
    list.scrollable = Some(true);
    list.can_scroll_forward = Some(false);
    list.can_scroll_backward = Some(true);
    let observation = observe(snapshot(vec![root(), list])).expect("observation");
    assert_eq!(observation.nodes[0].scrollable, None);
    assert_eq!(observation.nodes[1].scrollable, Some(true));
    assert_eq!(observation.nodes[1].can_scroll_forward, Some(false));
    assert_eq!(observation.nodes[1].can_scroll_backward, Some(true));

    let mut stray = node(1, Some(0), "text", "android.widget.TextView");
    stray.can_scroll_forward = Some(true);
    protocol_error(observe(snapshot(vec![root(), stray])));
}

#[test]
fn rejects_mismatched_and_unbounded_perception() {
    let base = snapshot(vec![root()]);
    let other_app = AndroidRunnerPerceptionSnapshotPayload { application_id: "other.app".into(), ..base.clone() };
    assert_eq!(protocol_error(observe(other_app)), mismatch("perception"));
    let role = snapshot(vec![node(0, None, "not-a-role", "android.app.Application")]);
    assert_eq!(protocol_error(observe(role)), mismatch("perception.role"));
    let incoherent = AndroidRunnerPerceptionSnapshotPayload { truncation_reason: Some("node_limit".into()), ..base };
    assert_eq!(protocol_error(observe(incoherent)), mismatch("perception.truncationReason"));
}

/// The full 16 KiB per field, with platform roles and the truncation reason counted in the total.
fn aggregate_text(delta: isize) -> AndroidRunnerPerceptionSnapshotPayload {
    let count: usize = 128;
    let last = (Protocol::MAXIMUM_PERCEPTION_AGGREGATE_TEXT_BYTES
        - (count - 1) * perception_limits::MAXIMUM_TEXT_BYTES
        - count
        - 1)
    .saturating_add_signed(delta);
    let nodes = (0..count)
        .map(|index| {
            let length = if index == count - 1 { last } else { perception_limits::MAXIMUM_TEXT_BYTES };
            let role = if index == 0 { "application" } else { "text" };
            labeled(node(index as i64, (index != 0).then_some(0), role, "r"), &"x".repeat(length))
        })
        .collect();
    AndroidRunnerPerceptionSnapshotPayload { truncated: true, truncation_reason: Some("r".into()), ..snapshot(nodes) }
}

#[test]
fn bounds_the_aggregate_perception_text() {
    for delta in [-1, 0] {
        let observation = observe(aggregate_text(delta)).expect("within the bound");
        assert_eq!(observation.nodes.len(), 128);
        assert!(observation.truncated);
    }
    assert_eq!(protocol_error(observe(aggregate_text(1))), mismatch("perception.aggregateTextBytes"));
}

fn screen_error(request_id: &str, code: &str, retryable: Option<bool>) -> RunnerResult<ScreenGeometry> {
    Protocol::screen_geometry(
        &error_body(request_id, code, "A system overlay covers the app.", retryable),
        request_id,
        "runner-1",
    )
}

#[test]
fn maps_the_overlay_error_and_distrusts_the_retired_code() {
    let error = trail_error(screen_error("screen-1", "system_overlay_present", None));
    assert_eq!(error.code.as_str(), "system_overlay_present");
    assert!(!error.retryable);
    protocol_error(screen_error("screen-1", "system_alert_present", None));
}

#[test]
fn a_capture_marked_retryable_is_a_transient_read() {
    use trail_runtime::SessionComponentFailure as _;
    let interrupted = trail_error(screen_error("perception-1", "capability_unavailable", Some(true)));
    assert_eq!(interrupted.code.as_str(), "capability_unavailable");
    assert!(interrupted.is_transient_read_failure());
    let unavailable = trail_error(screen_error("perception-1", "capability_unavailable", None));
    assert!(!unavailable.retryable);
}

#[test]
fn maps_bounded_runner_errors_and_rejects_untrusted_codes() {
    let accepted = trail_error(screen_error("screen-1", "application_not_foreground", None));
    assert_eq!(accepted.code.as_str(), "application_not_foreground");
    assert!(accepted.retryable);
    assert_eq!(protocol_error(screen_error("screen-1", "protocol_mismatch", None)), mismatch("runner.error.code"));
}

fn point(x: f64, y: f64) -> NormalizedPoint {
    NormalizedPoint::new(x, y).expect("point")
}

fn duration(milliseconds: u64) -> InputDuration {
    InputDuration::new(milliseconds).expect("duration")
}

fn target(stable: char, identifier: Option<&str>) -> ElementTarget {
    ElementTarget::new(ElementTargetSelectors {
        stable_id: Some(format!("stable-{}", stable.to_string().repeat(64))),
        accessibility_identifier: identifier.map(str::to_owned),
        role: identifier.map(|_| trail_runtime::PerceptionRole::TextField),
        ..Default::default()
    })
    .expect("target")
}

fn request(action_id: &str, action: PlatformInputAction) -> PlatformInputActionRequest {
    PlatformInputActionRequest {
        action_id: action_id.into(),
        action,
        grounding: None,
        scrolls_past_screen_reader: false,
        deadline: None,
    }
}

fn action_envelope(body: &[u8]) -> AndroidRunnerEnvelope<AndroidRunnerActionRequestPayload> {
    serde_json::from_slice(body).expect("decodes")
}

#[test]
fn encodes_the_complete_action_union() {
    use PhysicalInputAction as P;
    use PlatformElementInputAction as E;
    let (start, end) = (point(0.25, 0.4), point(0.75, 0.8));
    let (short, long) = (duration(100), duration(300));
    let target = target('b', Some("input-field"));
    let app = || APP.to_owned();
    let physical = PlatformInputAction::Physical;
    let element = PlatformInputAction::Element;
    let actions = [
        (physical(P::Tap { point: start }), "physical", "tap", None),
        (physical(P::DoubleTap { point: start }), "physical", "doubleTap", None),
        (physical(P::LongPress { point: start, duration: long }), "physical", "longPress", None),
        (physical(P::Swipe { from: start, to: end, duration: short }), "physical", "swipe", None),
        (
            physical(P::Drag { from: start, to: end, hold_duration: short, move_duration: long }),
            "physical",
            "drag",
            None,
        ),
        (physical(P::TypeFocused { text: "Olá 🌎".into() }), "physical", "type", Some("Olá 🌎".len())),
        (physical(P::PressKey { key: InputKey::Return, modifiers: Default::default() }), "physical", "pressKey", None),
        (physical(P::Home), "physical", "home", None),
        (physical(P::Back { best_effort: false }), "physical", "back", None),
        (physical(P::AppSwitcher), "physical", "appSwitcher", None),
        (element(E::Tap { application_id: app(), target: target.clone() }), "element", "tap", None),
        (element(E::DoubleTap { application_id: app(), target: target.clone() }), "element", "doubleTap", None),
        (
            element(E::LongPress { application_id: app(), target: target.clone(), duration: long }),
            "element",
            "longPress",
            None,
        ),
        (
            element(E::Type { application_id: app(), target, text: "segredo".into() }),
            "element",
            "type",
            Some("segredo".len()),
        ),
    ];
    for (index, (action, scope, kind, text_bytes)) in actions.into_iter().enumerate() {
        let action_id = format!("00000000-0000-0000-0000-{:012}", index + 1);
        let body = Protocol::action_body(&format!("request-{index}"), &request(&action_id, action)).expect("body");
        let envelope = action_envelope(&body);
        assert_eq!(envelope.kind, message_type::ACTION_PERFORM);
        assert_eq!(envelope.payload.action_id, action_id);
        assert_eq!(envelope.payload.scope, scope);
        assert_eq!(envelope.payload.kind, kind);
        assert_eq!(envelope.payload.text.map(|text| text.len()), text_bytes);
    }
}

#[test]
fn shake_stays_outside_the_runner_actions() {
    let shake =
        request("00000000-0000-0000-0000-000000000100", PlatformInputAction::Physical(PhysicalInputAction::Shake));
    let error = trail_error(Protocol::action_body("request-shake", &shake));
    assert_eq!(error.code.as_str(), "input_unsupported");
}

#[test]
fn rejects_a_stable_only_target() {
    let tap = request(
        "00000000-0000-0000-0000-000000000101",
        PlatformInputAction::Element(PlatformElementInputAction::Tap {
            application_id: APP.into(),
            target: target('a', None),
        }),
    );
    let error = trail_error(Protocol::action_body("action-1", &tap));
    assert_eq!(error.code.as_str(), "invalid_argument");
}

#[test]
fn validates_the_action_acknowledgement_and_never_echoes_typed_text() {
    let action_id = "00000000-0000-0000-0000-000000000102";
    let target = target('c', Some("input-field"));
    let typing = request(
        action_id,
        PlatformInputAction::Element(PlatformElementInputAction::Type {
            application_id: APP.into(),
            target: target.clone(),
            text: concat!("secret", "@", "example.com").into(),
        }),
    );
    let sent = action_envelope(&Protocol::action_body("request-102", &typing).expect("body"));
    let response = body(
        message_type::ACTION_PERFORMED,
        Some("request-102"),
        AndroidRunnerActionPerformedPayload {
            runner_instance_id: "runner-1".into(),
            action_id: action_id.into(),
            scope: "element".into(),
            kind: "type".into(),
            resolution: Some(AndroidRunnerActionResolutionPayload {
                method: "nativeElement".into(),
                target: sent.payload.target,
                point: None,
                end_point: None,
                frame_in_screen_points: Some(rect(10.0, 20.0, 100.0, 44.0)),
                geometry: None,
            }),
            resolution_nanoseconds: 10,
            dispatch_nanoseconds: 20,
            // The focus tap the Runner made before typing.
            touches: Some(vec![AndroidRunnerPerformedTouchPayload {
                kind: "tap".into(),
                points: vec![AndroidRunnerPerformedTouchPointPayload { x: 0.5, y: 0.25, ms: 0 }],
                duration_milliseconds: 0,
                start_milliseconds: 3,
            }]),
        },
    );
    let result = Protocol::action_result(&response, "request-102", "runner-1", &typing).expect("result");
    let resolution = result.resolution.expect("resolution");
    assert_eq!(resolution.method.as_str(), "nativeElement");
    let resolved = resolution.target.expect("target");
    assert_eq!(resolved.stable_id, None);
    assert_eq!(resolved.accessibility_identifier, target.accessibility_identifier);
    assert_eq!(resolved.role, target.role);
    assert_eq!(result.dispatch_nanoseconds, 20);
    assert_eq!(
        result.touches,
        [PerformedTouch {
            kind: ScreenTouchKind::Tap,
            points: vec![PerformedTouchPoint { x: 0.5, y: 0.25, ms: 0 }],
            duration_milliseconds: 0,
            start_milliseconds: 3,
        }]
    );
    assert!(!String::from_utf8_lossy(&response).contains(concat!("secret", "@", "example.com")));

    let other = request("00000000-0000-0000-0000-000000000104", typing.action.clone());
    assert_eq!(
        protocol_error(Protocol::action_result(&response, "request-102", "runner-1", &other)),
        mismatch("action.response")
    );
}

#[test]
fn maps_errors_raised_before_a_mutation_but_not_an_unknown_outcome() {
    let home =
        request("00000000-0000-0000-0000-000000000103", PlatformInputAction::Physical(PhysicalInputAction::Home));
    let answer = |code: &str| {
        Protocol::action_result(&error_body("request-103", code, "Refused.", None), "request-103", "runner-1", &home)
    };
    assert_eq!(trail_error(answer("input_unsupported")).code.as_str(), "input_unsupported");
    let changed = trail_error(answer("application_context_changed"));
    assert_eq!(changed.code.as_str(), "application_context_changed");
    assert!(!changed.retryable);
    assert_eq!(protocol_error(answer("action_outcome_unknown")), mismatch("runner.error.code"));
}

#[test]
fn canonical_yaml_matches_the_vocabulary() {
    let yaml = include_str!("../../../../../../android/Protocol/runner-protocol.yaml");
    use message_type as m;
    let microphone = AndroidRunnerPush::MicrophoneChanged;
    let mut values: Vec<String> = [
        "trail-runner-android",
        AndroidRunnerHandshakeExpectation::PRODUCT,
        AndroidRunnerHandshakeExpectation::PLATFORM,
        m::HANDSHAKE,
        m::ACCEPTED,
        m::PING,
        m::PONG,
        m::SHUTDOWN,
        m::CLOSING,
        m::SCREEN_GET,
        m::SCREEN,
        m::PERCEPTION_SNAPSHOT,
        m::PERCEPTION_SNAPSHOT_RESULT,
        m::ACCESSIBILITY_TREE,
        m::ACCESSIBILITY_TREE_RESULT,
        m::ACCESSIBILITY_HIT_TEST,
        m::ACCESSIBILITY_HIT_TEST_RESULT,
        m::CLIPBOARD_SUPPORT,
        m::CLIPBOARD_SUPPORT_RESULT,
        m::CLIPBOARD_READ,
        m::CLIPBOARD_READ_RESULT,
        m::CLIPBOARD_WRITE,
        m::CLIPBOARD_WRITE_RESULT,
        m::ACTION_PERFORM,
        m::ACTION_PERFORMED,
        m::MICROPHONE_SET,
        m::MICROPHONE_SET_RESULT,
        m::MICROPHONE_AUDIO,
        m::MICROPHONE_AUDIO_RESULT,
        m::SPEECH_START,
        m::SPEECH_STARTED,
        m::SPEECH_READ,
        m::SPEECH_READ_RESULT,
        m::MICROPHONE_CLEAR,
        m::MICROPHONE_CLEAR_RESULT,
        m::MICROPHONE_STATE,
        m::MICROPHONE_STATE_RESULT,
        m::ERROR,
        "reason (optional, when not active) is app_not_found or routing_refused",
        "payload.claims.daemonBootID",
        "payload.claims.sessionID",
        "payload.claims.generationOrdinal",
        "payload.elapsedRealtimeMs",
        "maximumPerceptionAggregateTextBytes: 2097152",
    ]
    .map(str::to_owned)
    .to_vec();
    values.extend([
        microphone.request_type().to_string(),
        microphone.answer_type().to_string(),
        microphone.changed_type().to_string(),
        format!("requestLimitBytes: {}", Protocol::MAXIMUM_CONTROL_FRAME_SIZE),
        format!("2 to {} bytes", Protocol::MAXIMUM_MICROPHONE_CHUNK_BYTES),
        format!("text is at most {} UTF-8 bytes", Protocol::MAXIMUM_SPEECH_TEXT_BYTES),
        format!("a WAV file of at most {} bytes", Protocol::MAXIMUM_SPEECH_WAV_BYTES),
        format!("maximumControlBytes: {}", Protocol::MAXIMUM_CONTROL_FRAME_SIZE),
        format!("maximumPerceptionResponseBytes: {}", Protocol::MAXIMUM_PERCEPTION_FRAME_SIZE),
        format!("maximumToolBytes: {}", Protocol::MAXIMUM_TOOL_FRAME_SIZE),
        format!("hardInboundBytes: {}", Protocol::MAXIMUM_INBOUND_FRAME_SIZE),
        format!("maximumIdentityFieldBytes: {}", Protocol::MAXIMUM_IDENTITY_FIELD_BYTES),
        format!("maximumRequestIDBytes: {}", Protocol::MAXIMUM_REQUEST_ID_BYTES),
        format!("maximumPerceptionTextBytesPerField: {}", perception_limits::MAXIMUM_TEXT_BYTES),
        format!("maximumAccessibilityNodes: {}", Protocol::MAXIMUM_ACCESSIBILITY_NODE_COUNT),
        format!("maximumAccessibilityDepth: {}", Protocol::MAXIMUM_ACCESSIBILITY_DEPTH),
        format!("maximumAccessibilityTextBytesPerField: {}", Protocol::MAXIMUM_ACCESSIBILITY_TEXT_BYTES_PER_FIELD),
        format!("maximumAccessibilityAggregateTextBytes: {}", Protocol::MAXIMUM_ACCESSIBILITY_AGGREGATE_TEXT_BYTES),
        format!("maximumClipboardTextBytes: {}", Protocol::MAXIMUM_CLIPBOARD_UTF8_BYTES),
    ]);
    for value in values {
        assert!(yaml.contains(&value), "missing canonical value: {value}");
    }
    assert!(yaml.contains(&format!("minor: {}", Protocol::VERSION.minor)));
    assert!(!yaml.contains("runner.stream"));
    assert!(!yaml.contains("\n      - protocol_mismatch"));
}

/// Keeps `Value` in the imports honest for the suites that read raw JSON.
#[test]
fn error_payload_omits_an_absent_retryable_mark() {
    let json: Value = serde_json::from_slice(&error_body("r", "timeout", "m", None)).expect("json");
    assert!(json["payload"].get("retryable").is_none());
}
