use trail_ios_shared::{VoiceOverFrame, VoiceOverLogAnnouncement, VoiceOverLogCursor, VoiceOverLogLine as Line};

fn parse(message: &str) -> Option<Line> {
    Line::parse(message)
}

fn speech(parts: &[&str]) -> Option<Line> {
    Some(Line::Speech(parts.iter().map(|part| (*part).to_owned()).collect()))
}

fn cursor(message: &str) -> VoiceOverLogCursor {
    match parse(message) {
        Some(Line::Cursor(cursor)) => cursor,
        other => panic!("expected a cursor, got {other:?}"),
    }
}

fn unrecognized(marker: &'static str) -> Option<Line> {
    Some(Line::Unrecognized { marker })
}

fn announcement(text: &str, pid: u32, process_name: Option<&str>) -> Option<Line> {
    Some(Line::Announcement(VoiceOverLogAnnouncement {
        text: text.to_owned(),
        pid: Some(pid),
        process_name: process_name.map(str::to_owned),
    }))
}

#[test]
fn ios_26_speech_keeps_portuguese_parts_and_drops_the_empty_action() {
    let message = "SEND req:[0xccb6fd380] OutputRequest:\nAction: 'selecionado'\nAction: 'Permissions'\nAction: 'Tabulação'\nAction: '2 de 4'\nAction: ''";
    assert_eq!(parse(message), speech(&["selecionado", "Permissions", "Tabulação", "2 de 4"]));
}

#[test]
fn ios_27_speech() {
    let message = "SEND req:[0x7c6d113c60] OutputRequest:\nAction: 'Sound'\nAction: 'Heading'";
    assert_eq!(parse(message), speech(&["Sound", "Heading"]));
}

#[test]
fn speech_text_with_a_comma_and_a_colon_stays_whole() {
    let text = "Every 2 s: 100 ms white flash and 100 ms 1 kHz beep, started together.";
    let message = format!("SEND req:[0x7c6d3d0d20] OutputRequest:\nAction: '{text}'");
    assert_eq!(parse(&message), speech(&[text]));
}

#[test]
fn the_speech_queue_running_an_utterance_is_the_voice_starting() {
    let message =
        "Run Item => Utterance [ id: DOLEpZ, voice: <nil>, priority: 0, behavior: stop, isoBehavior: replace]";
    assert_eq!(parse(message), Some(Line::SpeechStarted { utterance: Some("DOLEpZ".to_owned()) }));
    assert_eq!(parse("Run Item => Utterance"), Some(Line::SpeechStarted { utterance: None }));
}

#[test]
fn the_synthesizer_completing_an_utterance_names_it() {
    assert_eq!(
        parse("Completed utterance with id c1knth"),
        Some(Line::SpeechCompleted { utterance: "c1knth".to_owned() })
    );
    assert_eq!(parse("Completed utterance with id "), unrecognized("Completed utterance with id"));
}

#[test]
fn the_audio_queue_stopping_says_whether_the_voice_was_cut() {
    assert_eq!(parse("Stopping audio queue, canceling 0 pending buffers"), Some(Line::SpeechStopped { cut: false }));
    assert_eq!(parse("Stopping audio queue, canceling 3 pending buffers"), Some(Line::SpeechStopped { cut: true }));
}

#[test]
fn an_audio_queue_stop_without_a_buffer_count_is_unrecognized() {
    assert_eq!(parse("Stopping audio queue, canceling pending buffers"), unrecognized("Stopping audio queue"));
}

#[test]
fn the_speech_queues_other_states_are_not_used() {
    assert_eq!(parse("State => running"), None);
    assert_eq!(parse("WorkItems => []"), None);
}

#[test]
fn a_request_whose_actions_are_all_empty_is_speech_with_no_parts() {
    assert_eq!(parse("SEND req:[0x1] OutputRequest:\nAction: ''"), speech(&[]));
}

#[test]
fn an_output_request_without_any_action_line_is_unrecognized() {
    assert_eq!(parse("SEND req:[0x1] OutputRequest:"), unrecognized("OutputRequest"));
}

#[test]
fn cursor_on_ios_26_with_an_integer_frame() {
    let message = "Will set element: VOTElement 0xcca541f20 { <AXUIElement: 0xccaa9e6a0> } Permissions {{593, 36}, {127, 36}} com.trail.sample.nativeios";
    assert_eq!(
        cursor(message),
        VoiceOverLogCursor {
            label: Some("Permissions".to_owned()),
            frame: VoiceOverFrame { x: 593.0, y: 36.0, width: 127.0, height: 36.0 },
            bundle_id: Some("com.trail.sample.nativeios".to_owned()),
        }
    );
}

#[test]
fn cursor_on_ios_27_with_long_decimals() {
    let message = "Will set element: VOTElement 0x7c6c6aa000 { <AXUIElement: 0x7c6ca15740> } Sound {{170.66666666666666, 70.666666666666657}, {51.333333333333343, 20.666666666666671}} com.trail.sample.nativeios";
    let cursor = cursor(message);
    assert_eq!(cursor.label.as_deref(), Some("Sound"));
    assert_eq!(
        cursor.frame,
        VoiceOverFrame {
            x: 170.666_666_666_666_66,
            y: 70.666_666_666_666_66,
            width: 51.333_333_333_333_34,
            height: 20.666_666_666_666_67,
        }
    );
    assert_eq!(cursor.bundle_id.as_deref(), Some("com.trail.sample.nativeios"));
}

#[test]
fn cursor_label_with_a_comma_and_a_colon() {
    let message = "Will set element: VOTElement 0x7c6c9c7380 { <AXUIElement: 0x7c6ca355f0> } Every 2 s: 100 ms white flash and 100 ms 1 kHz beep, started together. {{43.833333333333343, 402.33333333333337}, {305.33333333333326, 30.333333333333314}} com.trail.sample.nativeios";
    let cursor = cursor(message);
    assert_eq!(cursor.label.as_deref(), Some("Every 2 s: 100 ms white flash and 100 ms 1 kHz beep, started together."));
    assert_eq!(cursor.bundle_id.as_deref(), Some("com.trail.sample.nativeios"));
}

#[test]
fn will_set_element_without_a_frame_is_unrecognized() {
    let message = "Will set element: VOTElement 0x1 { <AXUIElement: 0x2> } Journeys com.trail.sample.nativeios";
    assert_eq!(parse(message), unrecognized("Will set element"));
}

#[test]
fn lines_the_reader_does_not_use_are_none() {
    assert_eq!(
        parse(
            "Proposing current element: VOTElement 0xcca542a00 { <AXUIElement: 0xccaa9f720> } Journeys {{489, 36}, {104, 36}} com.trail.sample.nativeios"
        ),
        None
    );
    assert_eq!(parse("Task is marked complete: <_AXMOutputRequestTask: 0xcca8cbb00> -> 1"), None);
    assert_eq!(
        parse("Key State: 1, Character(s):  [0], Command: VOTEventCommandNextElement, Single Letter State: 0"),
        None
    );
}

#[test]
fn an_app_announcement_reads_text_pid_and_process_name() {
    let message = "VoiceOver Received note: Announcement. Data:{\n    data = \"Trail announcement: saved\";\n    pid = 1621;\n    processName = \"Trail Native Sample iOS\";\n    senderPid = 1621;\n}";
    assert_eq!(parse(message), announcement("Trail announcement: saved", 1621, Some("Trail Native Sample iOS")));
}

#[test]
fn an_announcement_with_an_escaped_quote_and_backslash_is_unescaped() {
    let message =
        "VoiceOver Received note: Announcement. Data:{\n    data = \"He said \\\"hi\\\" \\\\ ok\";\n    pid = 7;\n}";
    assert_eq!(parse(message), announcement("He said \"hi\" \\ ok", 7, None));
}

#[test]
fn an_announcement_with_null_or_missing_data_is_unrecognized() {
    let null = "VoiceOver Received note: Announcement. Data:{\n    data = \"<null>\";\n    pid = 7;\n}";
    assert_eq!(parse(null), unrecognized("Announcement"));
    assert_eq!(parse("VoiceOver Received note: Announcement. Data:{\n    pid = 7;\n}"), unrecognized("Announcement"));
}

#[test]
fn other_notes_are_not_used() {
    let message = "VoiceOver Received note: Layout Changed. Data:{\n    data = \"<null>\";\n    pid = 35;\n}";
    assert_eq!(parse(message), None);
}
