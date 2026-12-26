//! Commands and point moves, their receipts, and the reads of the reader's log.

use std::sync::Arc;
use std::time::{Duration, Instant, UNIX_EPOCH};

use trail_base::TrailErrorCode;
use trail_ios_device_accessibility::{IosDeviceVoiceOverSpeechFailure, IosDeviceVoiceOverSpeechFailureReason};
use trail_ios_device_diagnostics::IosDeviceCallError;
use trail_ios_shared::{VoiceOverOrigin, VoiceOverPhrase};
use trail_runtime::{NormalizedPoint, ScreenGeometry, ScreenRect};
use trail_tools::{
    AccessibilityNode, AccessibilityNodeInit, AccessibilityTreePayload, ApplicationAnnouncementKind, NormalizedRect,
    ScreenReaderCommand, ScreenReaderCommandEffect, ScreenReaderCommandPath, ScreenReaderCursor,
    ScreenReaderCursorTarget, ScreenReaderOperation, ScreenReaderSpeechMark, ScreenReaderUtteranceOrigin,
};

use super::FakeIosDeviceState;
use super::screen_reader_fakes::*;
use crate::IosDeviceToolsProvider;
use crate::screen_reader::{
    IosDeviceKeyChordSending, IosDeviceScreenReaderError, IosDeviceScreenReaderReading, IosDeviceTouchPause,
    IosDeviceVoiceOverGestures, IosDeviceVoiceOverKeys, utterances,
};

fn mark(value: u64) -> ScreenReaderSpeechMark {
    ScreenReaderSpeechMark::new(value)
}

fn no_pause() -> IosDeviceTouchPause {
    Arc::new(|_| Box::pin(std::future::ready(())))
}

fn viewport() -> ScreenRect {
    ScreenRect::new(0.0, 0.0, 400.0, 800.0).unwrap()
}

/// The reading as the provider hands it over once the connection answered the screen's viewport.
fn in_viewport(reading: IosDeviceScreenReaderReading) -> IosDeviceScreenReaderReading {
    IosDeviceScreenReaderReading { viewport: Some(viewport()), ..reading }
}

async fn perform(
    command: ScreenReaderCommand,
    keys: &dyn IosDeviceKeyChordSending,
    reader: Arc<FakeSpeechReader>,
    timing: crate::screen_reader::IosDeviceScreenReaderTiming,
) -> IosDeviceScreenReaderReading {
    IosDeviceToolsProvider::send_screen_reader_command(command, &FakeVoiceOver::new(true), keys, reader, timing)
        .await
        .unwrap()
        .observe()
        .await
}

fn tree() -> AccessibilityTreePayload {
    let node = |index, parent_index, depth, label: &str, x, y, width, height| {
        AccessibilityNode::new(AccessibilityNodeInit {
            index,
            parent_index,
            depth,
            label: Some(label.to_owned()),
            frame_in_screen_points: Some(ScreenRect::new(x, y, width, height).unwrap()),
            ..AccessibilityNodeInit::default()
        })
        .unwrap()
    };
    AccessibilityTreePayload::new(
        ScreenGeometry::new(viewport(), None, 2.0, None, None, None).unwrap(),
        vec![node(0, None, 0, "Screen", 0.0, 0.0, 400.0, 800.0), node(3, None, 1, "Row", 20.0, 100.0, 360.0, 40.0)],
        None,
        None,
        None,
    )
    .unwrap()
}

#[tokio::test]
async fn commands_and_point_moves_with_voice_over_off_send_nothing() {
    let voice_over = FakeVoiceOver::new(false);
    let touch = Arc::new(FakeMultiTouchSender::default());
    let keys = FakeKeyChordSender::default();
    let command = IosDeviceToolsProvider::send_screen_reader_command(
        ScreenReaderCommand::Next,
        &voice_over,
        &keys,
        FakeSpeechReader::new(),
        FAST_TIMING,
    )
    .await;
    let target = ScreenReaderCursorTarget::Point(NormalizedPoint::new(0.5, 0.5).unwrap());
    let moved = IosDeviceToolsProvider::send_screen_reader_cursor_move(
        &target,
        &voice_over,
        touch.clone(),
        true,
        FakeSpeechReader::new(),
        FAST_TIMING,
        no_pause(),
    )
    .await;
    for result in [command, moved] {
        let Err(IosDeviceScreenReaderError::Call(IosDeviceCallError::Trail(error))) = result else {
            panic!("expected screen_reader_state_mismatch")
        };
        assert_eq!(error.code, TrailErrorCode::ScreenReaderStateMismatch);
    }
    assert!(touch.sent().is_empty());
    assert!(keys.sent().is_empty());
}

#[tokio::test]
async fn every_command_sends_its_chord_and_a_silent_reader_gives_an_empty_receipt() {
    for command in ScreenReaderCommand::ALL {
        let keys = FakeKeyChordSender::default();
        let reading = perform(*command, &keys, FakeSpeechReader::new(), timing(5, 20)).await;
        let payload = IosDeviceToolsProvider::screen_reader_payload(reading, true);
        assert_eq!(payload.path, ScreenReaderCommandPath::Keyboard);
        assert_eq!(payload.cursor, None);
        assert!(payload.utterances.is_empty());
        assert_eq!(payload.effect, None);
        assert_eq!(keys.sent(), [IosDeviceVoiceOverKeys::chord(*command)]);
    }
}

#[tokio::test]
async fn sending_a_command_returns_before_any_wait_for_speech() {
    let keys = FakeKeyChordSender::default();
    let sent = tokio::time::timeout(
        Duration::from_secs(60),
        IosDeviceToolsProvider::send_screen_reader_command(
            ScreenReaderCommand::Next,
            &FakeVoiceOver::new(true),
            &keys,
            FakeSpeechReader::new(),
            timing(600_000, 600_000),
        ),
    )
    .await
    .expect("the send waited for speech")
    .unwrap();
    assert_eq!(keys.sent(), [IosDeviceVoiceOverKeys::chord(ScreenReaderCommand::Next)]);
    assert_eq!(sent.path, ScreenReaderCommandPath::Keyboard);
    assert!(sent.reader.is_some());
}

#[tokio::test]
async fn the_receipt_has_the_speech_after_the_key_and_the_normalized_cursor() {
    let reader = FakeSpeechReader::with_cursor(labeled_cursor(20.0, 50.0, 360.0, 40.0, "Before"));
    reader.say(&["old"], 1);
    let keys = SpeakingKeySender::new(reader.clone(), Some(cursor(20.0, 100.0, 360.0, 40.0)), &["Row", "Button"]);
    let reading = perform(ScreenReaderCommand::Next, &keys, reader.clone(), FAST_TIMING).await;
    assert_eq!(reader.starts(), 1);
    assert_eq!(keys.sent(), [IosDeviceVoiceOverKeys::chord(ScreenReaderCommand::Next)]);
    // "old" was said before the key: not part of the receipt.
    assert_eq!(reading.utterances.iter().map(|item| item.text.as_str()).collect::<Vec<_>>(), ["Row", "Button"]);
    let payload = IosDeviceToolsProvider::screen_reader_payload(in_viewport(reading), true);
    assert_eq!(payload.path, ScreenReaderCommandPath::Keyboard);
    assert_eq!(payload.utterances.iter().map(|item| item.mark).collect::<Vec<_>>(), [mark(2), mark(3)]);
    let placed = payload.cursor.unwrap();
    assert_eq!(placed.element_id, None);
    assert_eq!(placed.label.as_deref(), Some("Row"));
    assert_eq!(placed.application_id.as_deref(), Some("com.example.app"));
    assert_eq!(placed.frame, Some(NormalizedRect::new(0.05, 0.125, 0.9, 0.05).unwrap()));
    assert_eq!(payload.effect, Some(ScreenReaderCommandEffect::FocusMoved));
}

#[tokio::test]
async fn without_geometry_or_a_cursor_before_there_is_no_frame_and_no_effect() {
    let reader = FakeSpeechReader::new();
    let keys = SpeakingKeySender::new(reader.clone(), Some(cursor(20.0, 100.0, 360.0, 40.0)), &["Row"]);
    let reading = perform(ScreenReaderCommand::Next, &keys, reader, FAST_TIMING).await;
    // A connection that does not know its screen leaves the viewport out.
    let reading = reading.with_viewport(&FakeIosDeviceState::default()).await;
    assert_eq!(reading.viewport, None);
    let payload = IosDeviceToolsProvider::screen_reader_payload(reading, true);
    assert_eq!(
        payload.cursor,
        Some(ScreenReaderCursor {
            label: Some("Row".to_owned()),
            application_id: Some("com.example.app".to_owned()),
            ..ScreenReaderCursor::default()
        })
    );
    assert_eq!(payload.effect, None);
    assert_eq!(payload.utterances.iter().map(|item| item.text.as_str()).collect::<Vec<_>>(), ["Row"]);
}

fn silent_reading(before: bool, after: (f64, f64, f64, f64)) -> IosDeviceScreenReaderReading {
    let after = cursor(after.0, after.1, after.2, after.3);
    IosDeviceScreenReaderReading {
        path: ScreenReaderCommandPath::Keyboard,
        utterances: Vec::new(),
        cursor_before: before.then(|| after.clone()),
        cursor_after: Some(after),
        viewport: Some(viewport()),
    }
}

#[test]
fn a_rotor_command_the_log_shows_nothing_of_claims_no_effect() {
    let reading = silent_reading(true, (20.0, 50.0, 360.0, 40.0));
    assert!(IosDeviceToolsProvider::changes_only_the_rotor(ScreenReaderCommand::RotorNext));
    assert!(!IosDeviceToolsProvider::changes_only_the_rotor(ScreenReaderCommand::Next));
    assert_eq!(IosDeviceToolsProvider::screen_reader_payload(reading.clone(), false).effect, None);
    assert_eq!(
        IosDeviceToolsProvider::screen_reader_payload(reading, true).effect,
        Some(ScreenReaderCommandEffect::None)
    );
}

#[test]
fn a_cursor_frame_outside_the_screen_is_clamped() {
    let reading = silent_reading(false, (380.0, 780.0, 100.0, 100.0));
    let frame = IosDeviceToolsProvider::screen_reader_payload(reading, true).cursor.unwrap().frame.unwrap();
    assert!(frame.x + frame.width <= 1.0 && frame.y + frame.height <= 1.0);
}

#[test]
fn the_read_cursor_matches_the_tree_and_gives_the_element_id() {
    let mapped = IosDeviceToolsProvider::cursor_in_tree(cursor(20.0, 100.0, 360.0, 40.0), &tree());
    assert_eq!(mapped.element_id.as_deref(), Some("e3"));
}

#[tokio::test]
async fn a_cursor_that_did_not_move_but_spoke_is_spoke() {
    let reader = FakeSpeechReader::with_cursor(cursor(20.0, 100.0, 360.0, 40.0));
    let keys = SpeakingKeySender::new(reader.clone(), None, &["Scrolled"]);
    let reading = perform(ScreenReaderCommand::ScrollDown, &keys, reader, FAST_TIMING).await;
    assert_eq!(
        IosDeviceToolsProvider::screen_reader_payload(reading, true).effect,
        Some(ScreenReaderCommandEffect::Spoke)
    );
}

fn failures() -> [(IosDeviceVoiceOverSpeechFailure, &'static str); 3] {
    use IosDeviceVoiceOverSpeechFailureReason as Reason;
    [
        (IosDeviceVoiceOverSpeechFailure::new(Reason::VotNotRunning), "voiceover_not_running"),
        (IosDeviceVoiceOverSpeechFailure::new(Reason::StreamFailed("closed".into())), "voiceover_log_stream_failed"),
        (IosDeviceVoiceOverSpeechFailure::new(Reason::FormatUnknown), "voiceover_log_format_unknown"),
    ]
}

#[tokio::test]
async fn a_reader_that_cannot_start_never_blocks_the_key() {
    for (failure, _) in failures() {
        let keys = FakeKeyChordSender::default();
        let reading = perform(ScreenReaderCommand::Next, &keys, FakeSpeechReader::failing(failure), FAST_TIMING).await;
        let payload = IosDeviceToolsProvider::screen_reader_payload(reading, true);
        assert_eq!(keys.sent(), [IosDeviceVoiceOverKeys::chord(ScreenReaderCommand::Next)]);
        assert_eq!(payload.path, ScreenReaderCommandPath::Keyboard);
        assert_eq!(payload.cursor, None);
        assert!(payload.utterances.is_empty());
        assert_eq!(payload.effect, None);
    }
}

#[tokio::test]
async fn the_receipt_waits_for_quiet_and_stops_at_the_limit_when_nothing_is_said() {
    let reader = FakeSpeechReader::new();
    let speaking = SpeakingKeySender::new(reader.clone(), None, &["Hi"]);
    let started = Instant::now();
    perform(ScreenReaderCommand::Next, &speaking, reader, timing(30, 5_000)).await;
    assert!(started.elapsed() < Duration::from_secs(2));

    let started = Instant::now();
    perform(ScreenReaderCommand::Next, &FakeKeyChordSender::default(), FakeSpeechReader::new(), timing(10, 150)).await;
    assert!(started.elapsed() >= Duration::from_millis(140));
}

#[tokio::test]
async fn speech_maps_to_utterances_grouped_by_request() {
    let reader = FakeSpeechReader::new();
    reader.say(&["Settings", "Button"], 1);
    reader.say(&["Double tap to open"], 2);
    let on = FakeVoiceOver::new(true);
    let all = IosDeviceToolsProvider::read_screen_reader_speech(None, &on, reader.as_ref()).await.unwrap();
    assert_eq!(
        all.utterances.iter().map(|item| item.text.as_str()).collect::<Vec<_>>(),
        ["Settings", "Button", "Double tap to open"]
    );
    assert_eq!(
        all.utterances.iter().map(|item| item.group.as_deref()).collect::<Vec<_>>(),
        [Some("r1"), Some("r1"), Some("r2")]
    );
    assert_eq!(all.utterances.iter().map(|item| item.mark).collect::<Vec<_>>(), [mark(1), mark(2), mark(3)]);
    assert_eq!(all.utterances[0].timestamp, UNIX_EPOCH + Duration::from_secs(100));
    assert_eq!(all.next, mark(3));

    let newer = IosDeviceToolsProvider::read_screen_reader_speech(Some(mark(2)), &on, reader.as_ref()).await.unwrap();
    assert_eq!(newer.utterances.iter().map(|item| item.text.as_str()).collect::<Vec<_>>(), ["Double tap to open"]);
    assert_eq!(newer.next, mark(3));
}

#[test]
fn utterances_carry_the_origin_of_their_phrases() {
    let time = UNIX_EPOCH + Duration::from_secs(1);
    let phrase = |text, number, origin| {
        let mut phrase = VoiceOverPhrase::new(text, time, number, number);
        phrase.origin = origin;
        phrase
    };
    let mapped = utterances(&[
        phrase("a", 1, VoiceOverOrigin::Element),
        phrase("b", 2, VoiceOverOrigin::Announcement),
        phrase("c", 3, VoiceOverOrigin::System),
    ]);
    assert_eq!(
        mapped.iter().map(|item| item.origin).collect::<Vec<_>>(),
        [
            Some(ScreenReaderUtteranceOrigin::Element),
            Some(ScreenReaderUtteranceOrigin::Announcement),
            Some(ScreenReaderUtteranceOrigin::System),
        ]
    );
}

#[tokio::test]
async fn reading_speech_with_voice_over_off_is_empty_and_opens_no_reader() {
    let reader = FakeSpeechReader::new();
    let off = FakeVoiceOver::new(false);
    let payload =
        IosDeviceToolsProvider::read_screen_reader_speech(Some(mark(7)), &off, reader.as_ref()).await.unwrap();
    assert!(payload.utterances.is_empty());
    assert_eq!(payload.next, mark(7));
    let fresh = IosDeviceToolsProvider::read_screen_reader_speech(None, &off, reader.as_ref()).await.unwrap();
    assert_eq!(fresh.next, mark(0));
    assert_eq!(reader.starts(), 0);
}

#[tokio::test]
async fn announcements_map_to_application_announcements() {
    let reader = FakeSpeechReader::new();
    reader.announce("saved");
    reader.announce("sent");
    let on = FakeVoiceOver::new(true);
    let all = IosDeviceToolsProvider::read_application_announcements(None, &on, reader.as_ref()).await.unwrap();
    assert_eq!(all.announcements.iter().map(|item| item.text.as_str()).collect::<Vec<_>>(), ["saved", "sent"]);
    assert!(
        all.announcements
            .iter()
            .all(|item| item.kind == ApplicationAnnouncementKind::Announcement && item.priority.is_none())
    );
    assert_eq!(all.announcements.iter().map(|item| item.mark).collect::<Vec<_>>(), [mark(1), mark(2)]);
    assert_eq!(all.announcements[0].timestamp, UNIX_EPOCH + Duration::from_secs(200));
    assert_eq!(all.next, mark(2));
    let newer =
        IosDeviceToolsProvider::read_application_announcements(Some(mark(1)), &on, reader.as_ref()).await.unwrap();
    assert_eq!(newer.announcements.iter().map(|item| item.text.as_str()).collect::<Vec<_>>(), ["sent"]);
}

#[tokio::test]
async fn reading_announcements_with_voice_over_off_is_empty_and_opens_no_reader() {
    let reader = FakeSpeechReader::new();
    reader.announce("saved");
    let off = FakeVoiceOver::new(false);
    let payload =
        IosDeviceToolsProvider::read_application_announcements(Some(mark(7)), &off, reader.as_ref()).await.unwrap();
    assert!(payload.announcements.is_empty());
    assert_eq!(payload.next, mark(7));
    let fresh = IosDeviceToolsProvider::read_application_announcements(None, &off, reader.as_ref()).await.unwrap();
    assert_eq!(fresh.next, mark(0));
    assert_eq!(reader.starts(), 0);
}

#[tokio::test]
async fn reading_the_cursor_is_none_with_voice_over_off_or_none_seen() {
    let seen = cursor(20.0, 100.0, 360.0, 40.0);
    let read = async |enabled: bool, reader: Arc<FakeSpeechReader>| {
        IosDeviceToolsProvider::read_screen_reader_cursor(&FakeVoiceOver::new(enabled), reader.as_ref()).await.unwrap()
    };
    assert_eq!(read(false, FakeSpeechReader::with_cursor(seen.clone())).await, None);
    assert_eq!(read(true, FakeSpeechReader::new()).await, None);
    let last = read(true, FakeSpeechReader::with_cursor(seen.clone())).await;
    assert_eq!(last.as_ref(), Some(&seen));
    let mapped = IosDeviceToolsProvider::cursor_in_tree(seen, &tree());
    assert_eq!(mapped.element_id.as_deref(), Some("e3"));
    assert_eq!(mapped.rotor, None);
}

#[tokio::test]
async fn a_reader_that_cannot_open_fails_the_reads_with_its_reason() {
    let on = FakeVoiceOver::new(true);
    for (failure, reason) in failures() {
        let reader = FakeSpeechReader::failing(failure);
        let cursor = IosDeviceToolsProvider::read_screen_reader_cursor(&on, reader.as_ref()).await;
        let speech = IosDeviceToolsProvider::read_screen_reader_speech(None, &on, reader.as_ref()).await;
        let failed = [
            (cursor.map(drop), ScreenReaderOperation::CURSOR_READ),
            (speech.map(drop), ScreenReaderOperation::SPEECH_READ),
        ];
        for (result, operation) in failed {
            let Err(IosDeviceCallError::Trail(error)) = result else { panic!("expected capability_unavailable") };
            assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
            assert_eq!(error.detail_value("reason"), Some(reason));
            assert_eq!(error.detail_value("operation"), Some(operation));
        }
    }
}

#[tokio::test]
async fn the_change_signal_is_the_readers_and_there_is_none_with_voice_over_off() {
    let reader = FakeSpeechReader::new();
    let mut stream =
        IosDeviceToolsProvider::speech_change_signals(&FakeVoiceOver::new(true), reader.as_ref()).await.unwrap();
    reader.say(&["Hi"], 1);
    assert!(stream.next().await.is_some());
    let off = IosDeviceToolsProvider::speech_change_signals(&FakeVoiceOver::new(false), reader.as_ref()).await;
    let Err(IosDeviceCallError::Trail(error)) = off else { panic!("expected capability_unavailable") };
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
}

#[tokio::test]
async fn a_point_move_on_ios_26_is_refused_before_any_device_read_or_send() {
    let voice_over = FakeVoiceOver::new(true);
    let sender = Arc::new(FakeMultiTouchSender::default());
    let target = ScreenReaderCursorTarget::Point(NormalizedPoint::new(0.5, 0.5).unwrap());
    let result = IosDeviceToolsProvider::send_screen_reader_cursor_move(
        &target,
        &voice_over,
        sender.clone(),
        false,
        FakeSpeechReader::new(),
        FAST_TIMING,
        no_pause(),
    )
    .await;
    let Err(IosDeviceScreenReaderError::Call(IosDeviceCallError::Trail(error))) = result else {
        panic!("expected physical_unsupported")
    };
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert!(error.message.starts_with("iOS 26 does not let the host focus a point with VoiceOver on"));
    assert!(error.message.contains("screen-reader do next/previous (or first/last)"));
    assert_eq!(error.detail_value("reason"), Some("physical_unsupported"));
    assert_eq!(error.detail_value("operation"), Some(ScreenReaderOperation::CURSOR_MOVE));
    assert!(voice_over.calls().is_empty());
    assert!(sender.sent().is_empty());
}

#[tokio::test]
async fn a_point_move_sends_the_tap_and_returns_the_speech_and_cursor_it_caused() {
    let sender = Arc::new(FakeMultiTouchSender::default());
    let at = NormalizedPoint::new(0.3, 0.6).unwrap();
    let reader = FakeSpeechReader::new();
    let speaker = tokio::spawn({
        let reader = reader.clone();
        async move {
            // The device speaks after the touch started.
            tokio::time::sleep(Duration::from_millis(20)).await;
            reader.focus(cursor(20.0, 100.0, 360.0, 40.0));
            reader.say(&["Row"], 1);
        }
    });
    let reading = IosDeviceToolsProvider::send_screen_reader_cursor_move(
        &ScreenReaderCursorTarget::Point(at),
        &FakeVoiceOver::new(true),
        sender.clone(),
        true,
        reader,
        FAST_TIMING,
        no_pause(),
    )
    .await
    .unwrap()
    .observe()
    .await;
    speaker.await.unwrap();
    let payload = IosDeviceToolsProvider::screen_reader_payload(in_viewport(reading), true);
    assert_eq!(payload.path, ScreenReaderCommandPath::Gesture);
    assert_eq!(payload.utterances.iter().map(|item| item.text.as_str()).collect::<Vec<_>>(), ["Row"]);
    let placed = payload.cursor.unwrap();
    assert_eq!(placed.element_id, None);
    assert_eq!(placed.frame, Some(NormalizedRect::new(0.05, 0.125, 0.9, 0.05).unwrap()));
    let frames = IosDeviceVoiceOverGestures::frames_for_explore_point(at);
    assert_eq!(sender.sent(), frames.iter().map(|frame| frame.contacts.clone()).collect::<Vec<_>>());
}

#[tokio::test]
async fn a_move_to_an_element_is_physical_unsupported_in_the_step() {
    let sender = Arc::new(FakeMultiTouchSender::default());
    let result = IosDeviceToolsProvider::send_screen_reader_cursor_move(
        &ScreenReaderCursorTarget::Element { id: "e1".to_owned() },
        &FakeVoiceOver::new(true),
        sender.clone(),
        true,
        FakeSpeechReader::new(),
        FAST_TIMING,
        no_pause(),
    )
    .await;
    let Err(IosDeviceScreenReaderError::Call(IosDeviceCallError::Trail(error))) = result else {
        panic!("expected physical_unsupported")
    };
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(error.detail_value("reason"), Some("physical_unsupported"));
    assert_eq!(error.detail_value("operation"), Some(ScreenReaderOperation::CURSOR_MOVE));
    assert!(sender.sent().is_empty());
}
