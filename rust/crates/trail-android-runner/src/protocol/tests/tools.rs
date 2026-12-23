use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use trail_android::{
    AndroidRunnerMicrophoneResult, AndroidRunnerMicrophoneState, AndroidRunnerSpeech, AndroidRunnerSpeechFailure,
    AndroidRunnerSpeechRequest,
};
use trail_runtime::{NormalizedPoint, ScreenPixelSize};

use super::*;
use crate::protocol::*;

const REQUEST: &str = "tools-request-1";
const RUNNER: &str = "runner-instance-1";

fn answer<P: Serialize>(kind: &str, payload: P) -> Vec<u8> {
    sized_body(kind, Some(REQUEST), payload, Protocol::MAXIMUM_TOOL_FRAME_SIZE)
}

fn sent<P: serde::de::DeserializeOwned>(body: RunnerResult<Vec<u8>>) -> AndroidRunnerEnvelope<P> {
    serde_json::from_slice(&body.expect("body")).expect("decodes")
}

#[test]
fn accessibility_requests_carry_the_fixed_contract() {
    let tree: AndroidRunnerEnvelope<AndroidRunnerAccessibilityTreeRequestPayload> =
        sent(Protocol::accessibility_tree_body(REQUEST, 3000, 60));
    assert_eq!(tree.kind, message_type::ACCESSIBILITY_TREE);
    assert_eq!((tree.payload.maximum_node_count, tree.payload.maximum_depth), (3000, 60));
    let point = NormalizedPoint::new(0.25, 0.75).expect("point");
    let hit: AndroidRunnerEnvelope<AndroidRunnerAccessibilityHitTestRequestPayload> =
        sent(Protocol::accessibility_hit_test_body(REQUEST, point, 3000, 60));
    assert_eq!(hit.kind, message_type::ACCESSIBILITY_HIT_TEST);
    assert_eq!((hit.payload.x, hit.payload.y), (point.x, point.y));
    protocol_error(Protocol::accessibility_tree_body(REQUEST, 2999, 60));
    protocol_error(Protocol::accessibility_tree_body(REQUEST, 3000, 59));
}

fn geometry() -> AndroidRunnerScreenGeometryPayload {
    AndroidRunnerScreenGeometryPayload {
        viewport_in_screen_points: rect(0.0, 0.0, 100.0, 200.0),
        pixel_size: Some(AndroidRunnerScreenPixelSizePayload { width: 200, height: 400 }),
        scale: 2.0,
        orientation: "portrait".into(),
        device_physical_orientation: Some("portrait".into()),
        surface_rotation: None,
        corner_radii: None,
    }
}

fn node(index: i64, parent: Option<i64>, depth: i64) -> AndroidRunnerAccessibilityNodePayload {
    AndroidRunnerAccessibilityNodePayload {
        index,
        parent_index: parent,
        depth,
        role: None,
        subrole: None,
        label: None,
        identifier: None,
        value: None,
        help: None,
        placeholder: None,
        role_description: None,
        frame_in_screen_points: Some(rect((index * 10) as f64, (index * 20) as f64, 80.0, 44.0)),
        enabled: Some(true),
        focused: Some(false),
        selected: Some(false),
        traits_raw: Some(0),
        secure: false,
        heading: None,
        checkable: None,
        checked: None,
        class_name: None,
        package_name: None,
    }
}

fn labeled(
    mut node: AndroidRunnerAccessibilityNodePayload,
    role: &str,
    label: Option<&str>,
) -> AndroidRunnerAccessibilityNodePayload {
    node.role = Some(role.into());
    node.label = label.map(str::to_owned);
    node
}

fn tree_payload(nodes: Vec<AndroidRunnerAccessibilityNodePayload>) -> AndroidRunnerAccessibilityTreePayload {
    AndroidRunnerAccessibilityTreePayload {
        runner_instance_id: RUNNER.into(),
        geometry: geometry(),
        nodes,
        application_id: None,
        truncation_reason: None,
    }
}

fn read_tree(payload: AndroidRunnerAccessibilityTreePayload) -> RunnerResult<AndroidRunnerAccessibilitySnapshot> {
    let body = answer(message_type::ACCESSIBILITY_TREE_RESULT, payload);
    Protocol::accessibility_tree_snapshot(&body, REQUEST, RUNNER, 3000, 60)
}

#[test]
fn decodes_accessibility_tree_and_hit_test() {
    let window = labeled(node(0, None, 0), "window", None);
    let mut pin = labeled(node(1, Some(0), 1), "secure-text-field", Some("PIN"));
    pin.secure = true;
    let tree = read_tree(tree_payload(vec![window, pin.clone()])).expect("tree");
    assert_eq!(tree.nodes.iter().map(|node| node.index).collect::<Vec<_>>(), [0, 1]);
    assert_eq!(tree.nodes[1].parent_index, Some(0));
    assert!(tree.nodes[1].secure);
    assert_eq!(tree.nodes[1].value, None);
    assert_eq!(tree.geometry.pixel_size, Some(ScreenPixelSize::new(200, 400).expect("size")));

    let body = answer(
        message_type::ACCESSIBILITY_HIT_TEST_RESULT,
        AndroidRunnerAccessibilityHitTestPayload {
            runner_instance_id: RUNNER.into(),
            geometry: geometry(),
            node: Some(pin),
        },
    );
    let hit = Protocol::accessibility_hit_test_result(&body, REQUEST, RUNNER, 3000, 60).expect("hit");
    let found = hit.node.expect("node");
    assert_eq!(found.index, 1);
    assert_eq!(found.label.as_deref(), Some("PIN"));
}

#[test]
fn accessibility_nodes_carry_heading_and_check_state() {
    let window = labeled(node(0, None, 0), "window", None);
    let mut title = labeled(node(1, Some(0), 1), "StaticText", Some("Settings"));
    title.heading = Some(true);
    title.checkable = Some(false);
    let mut toggle = labeled(node(2, Some(0), 1), "Switch", Some("Wi-Fi"));
    toggle.heading = Some(false);
    toggle.checkable = Some(true);
    toggle.checked = Some(false);
    let tree = read_tree(tree_payload(vec![window, title, toggle])).expect("tree");
    assert_eq!((tree.nodes[0].heading, tree.nodes[0].checkable), (None, None));
    assert_eq!(tree.nodes[1].heading, Some(true));
    assert_eq!(tree.nodes[2].checkable, Some(true));
    assert_eq!(tree.nodes[2].checked, Some(false));

    let mut orphan = node(0, None, 0);
    orphan.checked = Some(true);
    protocol_error(read_tree(tree_payload(vec![orphan])));
}

#[test]
fn accessibility_tree_carries_owner_and_truncation() {
    let mut root = labeled(node(0, None, 0), "window", None);
    root.class_name = Some("android.widget.FrameLayout".into());
    root.package_name = Some("com.example.app".into());
    let tree = read_tree(AndroidRunnerAccessibilityTreePayload {
        application_id: Some("com.example.app".into()),
        truncation_reason: Some("node_limit".into()),
        ..tree_payload(vec![root.clone()])
    })
    .expect("tree");
    assert_eq!(tree.nodes[0].class_name.as_deref(), Some("android.widget.FrameLayout"));
    assert_eq!(tree.nodes[0].package_name.as_deref(), Some("com.example.app"));
    assert_eq!(tree.application_id.as_deref(), Some("com.example.app"));
    assert_eq!(tree.truncation_reason.as_deref(), Some("node_limit"));
    protocol_error(read_tree(AndroidRunnerAccessibilityTreePayload {
        truncation_reason: Some("probe_limit".into()),
        ..tree_payload(vec![root])
    }));
}

#[test]
fn rejects_malformed_accessibility() {
    let with = |change: fn(&mut AndroidRunnerAccessibilityNodePayload)| {
        let mut only = node(0, None, 0);
        change(&mut only);
        vec![only]
    };
    let cases = [
        ("index", vec![node(1, None, 0)]),
        ("parent", vec![node(0, None, 0), node(1, None, 1)]),
        ("depth", vec![node(0, None, 61)]),
        (
            "secureValue",
            with(|node| {
                node.value = Some("secret".into());
                node.secure = true;
            }),
        ),
        ("text", with(|node| node.label = Some("x".repeat(16385)))),
        (
            "aggregateText",
            (0..129)
                .map(|index| {
                    let mut node = node(index, None, 0);
                    node.label = Some("x".repeat(16384));
                    node
                })
                .collect(),
        ),
    ];
    for (name, nodes) in cases {
        let result = read_tree(tree_payload(nodes));
        assert!(matches!(result, Err(AndroidRunnerError::Protocol(_))), "{name}: {result:?}");
    }
}

#[test]
fn rejects_accessibility_correlation_and_geometry_mismatches() {
    let nodes = vec![node(0, None, 0)];
    let other = sized_body(
        message_type::ACCESSIBILITY_TREE_RESULT,
        Some("other-request"),
        tree_payload(nodes.clone()),
        Protocol::MAXIMUM_TOOL_FRAME_SIZE,
    );
    protocol_error(Protocol::accessibility_tree_snapshot(&other, REQUEST, RUNNER, 3000, 60));
    let invalid = AndroidRunnerScreenGeometryPayload {
        viewport_in_screen_points: rect(0.0, 0.0, -1.0, 200.0),
        pixel_size: None,
        scale: 1.0,
        device_physical_orientation: None,
        ..geometry()
    };
    protocol_error(read_tree(AndroidRunnerAccessibilityTreePayload { geometry: invalid, ..tree_payload(nodes) }));
}

#[test]
fn regional_locales_round_trip() {
    let read: AndroidRunnerEnvelope<AndroidRunnerEmptyPayload> = sent(Protocol::regional_locales_read_body(REQUEST));
    assert_eq!(read.kind, message_type::REGIONAL_LOCALES_READ);
    let languages = vec!["pt-BR".to_owned(), "en-US".to_owned()];
    let write: AndroidRunnerEnvelope<AndroidRunnerRegionalLocalesPayload> =
        sent(Protocol::regional_locales_write_body(REQUEST, &languages));
    assert_eq!(write.kind, message_type::REGIONAL_LOCALES_WRITE);
    assert_eq!(write.payload.languages, languages);
    for invalid in [vec![], vec!["pt BR".to_owned()], vec!["en".to_owned(); 17]] {
        trail_error(Protocol::regional_locales_write_body(REQUEST, &invalid));
    }
    let result = answer(
        message_type::REGIONAL_LOCALES_READ_RESULT,
        AndroidRunnerRegionalLocalesResultPayload { runner_instance_id: RUNNER.into(), languages: languages.clone() },
    );
    let parse = |kind| Protocol::regional_locales(&result, REQUEST, RUNNER, kind);
    assert_eq!(parse(message_type::REGIONAL_LOCALES_READ_RESULT).expect("languages"), languages);
    protocol_error(parse(message_type::REGIONAL_LOCALES_WRITE_RESULT));
}

#[test]
fn supported_regional_lists_are_validated() {
    let request: AndroidRunnerEnvelope<AndroidRunnerEmptyPayload> =
        sent(Protocol::regional_supported_read_body(REQUEST));
    assert_eq!(request.kind, message_type::REGIONAL_SUPPORTED_READ);
    let parse = |languages: &[&str], time_zones: &[&str], kind: &str| {
        let body = answer(
            kind,
            AndroidRunnerRegionalSupportedResultPayload {
                runner_instance_id: RUNNER.into(),
                languages: languages.iter().map(|&value| value.to_owned()).collect(),
                time_zones: time_zones.iter().map(|&value| value.to_owned()).collect(),
            },
        );
        Protocol::regional_supported(&body, REQUEST, RUNNER)
    };
    let result = message_type::REGIONAL_SUPPORTED_READ_RESULT;
    let supported = parse(&["pt-BR", "en-US"], &["America/Sao_Paulo"], result).expect("supported");
    assert_eq!(supported.languages, ["pt-BR", "en-US"]);
    assert_eq!(supported.time_zones, ["America/Sao_Paulo"]);
    protocol_error(parse(&["pt BR"], &[], result));
    protocol_error(parse(&[], &[""], result));
    protocol_error(parse(&[], &[], message_type::REGIONAL_LOCALES_READ_RESULT));
}

#[test]
fn fused_mock_location_round_trip() {
    let set: AndroidRunnerEnvelope<AndroidRunnerFusedMockSetPayload> =
        sent(Protocol::location_fused_mock_set_body(REQUEST, -23.55, -46.63));
    assert_eq!(set.kind, message_type::LOCATION_FUSED_MOCK_SET);
    assert_eq!(set.payload, AndroidRunnerFusedMockSetPayload { latitude: -23.55, longitude: -46.63 });
    assert!(Protocol::location_fused_mock_set_body(REQUEST, 91.0, 0.0).is_err());
    let clear: AndroidRunnerEnvelope<AndroidRunnerEmptyPayload> =
        sent(Protocol::location_fused_mock_clear_body(REQUEST));
    assert_eq!(clear.kind, message_type::LOCATION_FUSED_MOCK_CLEAR);

    let parse = |active: bool, reason: Option<&str>| {
        let body = answer(
            message_type::LOCATION_FUSED_MOCK_SET_RESULT,
            AndroidRunnerFusedMockResultPayload {
                runner_instance_id: RUNNER.into(),
                active,
                reason: reason.map(str::to_owned),
            },
        );
        Protocol::fused_mock_result(&body, REQUEST, RUNNER, message_type::LOCATION_FUSED_MOCK_SET_RESULT)
    };
    assert_eq!(parse(true, None).expect("result"), AndroidRunnerFusedMockResult { active: true, reason: None });
    assert_eq!(
        parse(false, Some("play_services_unavailable")).expect("result"),
        AndroidRunnerFusedMockResult { active: false, reason: Some("play_services_unavailable".into()) }
    );
    protocol_error(parse(false, Some("made_up")));
}

fn set_body(package: &str, audio_bytes: i64, repeats: bool, live: bool) -> RunnerResult<Vec<u8>> {
    Protocol::microphone_set_body(REQUEST, package, audio_bytes, repeats, live)
}

#[test]
fn microphone_requests_are_strict() {
    let set: AndroidRunnerEnvelope<AndroidRunnerMicrophoneSetPayload> =
        sent(set_body("com.example.app", 96_000, true, false));
    assert_eq!(set.kind, message_type::MICROPHONE_SET);
    let expected = |audio_bytes, loop_audio, live| AndroidRunnerMicrophoneSetPayload {
        package_name: "com.example.app".into(),
        audio_bytes,
        loop_audio,
        live,
    };
    assert_eq!(set.payload, expected(96_000, true, false));
    let live: AndroidRunnerEnvelope<AndroidRunnerMicrophoneSetPayload> =
        sent(set_body("com.example.app", 0, false, true));
    assert_eq!(live.payload, expected(0, false, true));
    assert!(set_body("com.example.app", 2, false, true).is_err());
    assert!(set_body("com.example.app", 0, true, true).is_err());
    for (package, audio_bytes) in [
        ("com.example.app", 3),
        ("com.example.app", -2),
        ("com.example.app", Protocol::MAXIMUM_MICROPHONE_AUDIO_BYTES + 2),
        ("example", 0),
        ("com..example", 0),
        ("com.1example", 0),
        ("com.example'; reboot", 0),
    ] {
        assert!(set_body(package, audio_bytes, false, false).is_err(), "{package} {audio_bytes}");
    }

    let chunk: Vec<u8> = (0..600).map(|value| (value % 251) as u8).collect();
    let audio_body = Protocol::microphone_audio_body(REQUEST, 4, &chunk).expect("body");
    assert!(!audio_body.contains(&b'\n'));
    let audio: AndroidRunnerEnvelope<AndroidRunnerMicrophoneAudioPayload> = sent(Ok(audio_body));
    assert_eq!(audio.kind, message_type::MICROPHONE_AUDIO);
    assert_eq!(audio.payload, AndroidRunnerMicrophoneAudioPayload { offset: 4, audio_base64: STANDARD.encode(&chunk) });
    let largest =
        Protocol::microphone_audio_body(REQUEST, 0, &vec![0; Protocol::MAXIMUM_MICROPHONE_CHUNK_BYTES]).expect("body");
    assert!(largest.len() <= Protocol::MAXIMUM_CONTROL_FRAME_SIZE);
    let too_long = Protocol::MAXIMUM_MICROPHONE_CHUNK_BYTES + 2;
    for (offset, count) in [(0, 0), (0, 3), (1, 2), (-2, 2), (0, too_long)] {
        assert!(Protocol::microphone_audio_body(REQUEST, offset, &vec![0; count]).is_err(), "{offset} {count}");
    }

    let stream_body = Protocol::microphone_stream_body(REQUEST, &chunk).expect("body");
    assert!(!stream_body.contains(&b'\n'));
    let stream: AndroidRunnerEnvelope<AndroidRunnerMicrophoneStreamPayload> = sent(Ok(stream_body));
    assert_eq!(stream.kind, message_type::MICROPHONE_STREAM);
    assert_eq!(stream.payload, AndroidRunnerMicrophoneStreamPayload { audio_base64: STANDARD.encode(&chunk) });
    for count in [0, 3, too_long] {
        assert!(Protocol::microphone_stream_body(REQUEST, &vec![0; count]).is_err(), "{count}");
    }

    for (body, kind) in [
        (Protocol::microphone_clear_body(REQUEST), message_type::MICROPHONE_CLEAR),
        (Protocol::microphone_state_body(REQUEST), message_type::MICROPHONE_STATE),
        (Protocol::subscribe_body(AndroidRunnerPush::MicrophoneChanged, REQUEST), "runner.microphone.subscribe"),
    ] {
        let envelope: AndroidRunnerEnvelope<AndroidRunnerEmptyPayload> = sent(body);
        assert_eq!(envelope.kind, kind);
    }
}

#[test]
fn microphone_results_are_validated() {
    let result = |runner: &str, active: bool, reason: Option<&str>, kind: &str| {
        let body = answer(
            kind,
            AndroidRunnerMicrophoneResultPayload {
                runner_instance_id: runner.into(),
                active,
                reason: reason.map(str::to_owned),
            },
        );
        Protocol::microphone_result(&body, REQUEST, RUNNER, message_type::MICROPHONE_SET_RESULT)
    };
    let set = message_type::MICROPHONE_SET_RESULT;
    assert_eq!(result(RUNNER, true, None, set).expect("result"), AndroidRunnerMicrophoneResult::new(true, None));
    assert_eq!(
        result(RUNNER, false, Some("routing_refused"), set).expect("result"),
        AndroidRunnerMicrophoneResult::new(false, Some("routing_refused".into()))
    );
    protocol_error(result(RUNNER, false, Some("made_up"), set));
    protocol_error(result(RUNNER, true, Some("app_not_found"), set));
    protocol_error(result("another-runner", true, None, set));
    protocol_error(result(RUNNER, false, None, message_type::MICROPHONE_CLEAR_RESULT));

    let refused = answer(
        message_type::MICROPHONE_AUDIO_RESULT,
        AndroidRunnerMicrophoneAudioResultPayload { runner_instance_id: RUNNER.into(), accepted: false },
    );
    let accepted =
        Protocol::microphone_audio_accepted(&refused, REQUEST, RUNNER, message_type::MICROPHONE_AUDIO_RESULT);
    assert!(!accepted.expect("answer"));

    let state = |active: bool, recording: bool, recordings: i64| {
        let body = answer(
            message_type::MICROPHONE_STATE_RESULT,
            AndroidRunnerMicrophoneStatePayload { runner_instance_id: RUNNER.into(), active, recording, recordings },
        );
        Protocol::microphone_state(&body, REQUEST, RUNNER)
    };
    assert_eq!(
        state(true, true, 2).expect("state"),
        AndroidRunnerMicrophoneState { active: true, recording: true, recordings: 2 }
    );
    protocol_error(state(true, false, -1));
    protocol_error(state(false, true, 1));

    let push =
        body("runner.microphone.changed", None, AndroidRunnerInstancePayload { runner_instance_id: RUNNER.into() });
    assert_eq!(Protocol::push(&push), Some(AndroidRunnerPush::MicrophoneChanged));
}

#[test]
fn speech_requests_are_strict() {
    let speech = |text: &str, voice: Option<&str>, language: Option<&str>| AndroidRunnerSpeechRequest {
        text: text.into(),
        voice: voice.map(str::to_owned),
        language: language.map(str::to_owned),
    };
    let start: AndroidRunnerEnvelope<AndroidRunnerSpeechStartPayload> =
        sent(Protocol::speech_start_body(REQUEST, &speech("Good morning", None, Some("en-US"))));
    assert_eq!(start.kind, message_type::SPEECH_START);
    let expected =
        AndroidRunnerSpeechStartPayload { text: "Good morning".into(), voice: None, language: Some("en-US".into()) };
    assert_eq!(start.payload, expected);
    let long = "a".repeat(Protocol::MAXIMUM_SPEECH_TEXT_BYTES + 1);
    for refused in [speech(" ", None, None), speech(&long, None, None), speech("Hi", Some(""), None)] {
        assert!(Protocol::speech_start_body(REQUEST, &refused).is_err());
    }
    let read: AndroidRunnerEnvelope<AndroidRunnerSpeechReadPayload> = sent(Protocol::speech_read_body(REQUEST, 7));
    assert_eq!((read.kind.as_str(), read.payload.id), (message_type::SPEECH_READ, 7));
}

#[test]
fn speech_answers_are_validated() {
    let read = |state: &str, wav: Option<&[u8]>, reason: Option<&str>| {
        let body = answer(
            message_type::SPEECH_READ_RESULT,
            AndroidRunnerSpeechStatePayload {
                runner_instance_id: RUNNER.into(),
                state: state.into(),
                wav_base64: wav.map(|wav| STANDARD.encode(wav)),
                reason: reason.map(str::to_owned),
            },
        );
        Protocol::speech(&body, REQUEST, RUNNER)
    };
    assert_eq!(read("pending", None, None).expect("pending"), AndroidRunnerSpeech::Pending);
    assert_eq!(read("done", Some(b"RIFF"), None).expect("done"), AndroidRunnerSpeech::Done(b"RIFF".to_vec()));
    assert_eq!(
        read("failed", None, Some("no_voice")).expect("failed"),
        AndroidRunnerSpeech::Failed(AndroidRunnerSpeechFailure::NoVoice)
    );
    protocol_error(read("done", None, None));
    protocol_error(read("done", Some(b""), None));
    protocol_error(read("pending", None, Some("no_voice")));
    protocol_error(read("failed", None, Some("made_up")));
}

fn read_result(text_base64: String) -> Vec<u8> {
    answer(
        message_type::CLIPBOARD_READ_RESULT,
        AndroidRunnerClipboardReadPayload { runner_instance_id: RUNNER.into(), text_base64 },
    )
}

fn write_result(byte_count: i64) -> Vec<u8> {
    answer(
        message_type::CLIPBOARD_WRITE_RESULT,
        AndroidRunnerClipboardWriteResultPayload { runner_instance_id: RUNNER.into(), byte_count },
    )
}

#[test]
fn clipboard_round_trips_utf8_and_byte_counts() {
    let text = "Olá, Android 👋";
    let write: AndroidRunnerEnvelope<AndroidRunnerClipboardWritePayload> =
        sent(Protocol::clipboard_write_body(REQUEST, text));
    assert_eq!(write.kind, message_type::CLIPBOARD_WRITE);
    assert_eq!(STANDARD.decode(write.payload.text_base64).expect("base64"), text.as_bytes());
    let count = Protocol::clipboard_write_byte_count(&write_result(text.len() as i64), REQUEST, RUNNER, text.len());
    assert_eq!(count.expect("count"), text.len());
    let read = Protocol::clipboard_read_text(&read_result(STANDARD.encode(text)), REQUEST, RUNNER);
    assert_eq!(read.expect("text"), text);
}

#[test]
fn clipboard_support_preserves_read_write_asymmetry() {
    let request: AndroidRunnerEnvelope<AndroidRunnerEmptyPayload> = sent(Protocol::clipboard_support_body(REQUEST));
    assert_eq!(request.kind, message_type::CLIPBOARD_SUPPORT);
    let response = answer(
        message_type::CLIPBOARD_SUPPORT_RESULT,
        AndroidRunnerClipboardSupportPayload { runner_instance_id: RUNNER.into(), read: true, write: false },
    );
    let support = Protocol::clipboard_tools_support(&response, REQUEST, RUNNER).expect("support");
    assert!(support.read && !support.write);
}

#[test]
fn rejects_invalid_clipboard_payloads() {
    const LIMIT: usize = 4 * 1024 * 1024;
    let read = |text_base64| Protocol::clipboard_read_text(&read_result(text_base64), REQUEST, RUNNER);
    protocol_error(read(STANDARD.encode([0xC3, 0x28])));
    protocol_error(read("not base64".to_owned()));
    protocol_error(read(STANDARD.encode(vec![0x41; LIMIT + 1])));
    trail_error(Protocol::clipboard_write_body(REQUEST, &"x".repeat(LIMIT + 1)));
    protocol_error(Protocol::clipboard_write_byte_count(&write_result(3), REQUEST, RUNNER, 4));
}
