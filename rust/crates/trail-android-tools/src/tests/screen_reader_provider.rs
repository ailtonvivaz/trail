//! What a TalkBack receipt says: its effect, its cursor, its speech timing and the chords sent.

use std::time::{Duration, SystemTime, UNIX_EPOCH};

use trail_android::{AndroidTalkBackKeymap, AndroidTalkBackShortcut as Shortcut};
use trail_android_runner::{AndroidRunnerScreenReaderEntry, AndroidRunnerScreenReaderFocus};
use trail_base::{TrailError, TrailErrorCode};
use trail_runtime::{ScreenGeometry, ScreenPixelSize, ScreenRect};
use trail_tools::{
    AccessibilityNode, AccessibilityNodeInit, AccessibilityTreePayload, ScreenReaderCommand as Command,
    ScreenReaderCommandEffect, ScreenReaderSpeechMark, ScreenReaderUtterance,
};

use super::{TalkBackCommandPath, after_dispatch, speech_wait, talkback_path};
use crate::screen_reader::{TalkBackFeedback, cursor, effect, feedback, utterances};

fn focus_in(left: i64, text: &str, package: Option<&str>) -> AndroidRunnerScreenReaderFocus {
    AndroidRunnerScreenReaderFocus {
        left,
        top: 0,
        right: left + 100,
        bottom: 50,
        text: Some(text.to_owned()),
        view_id: Some("id/a".to_owned()),
        package_name: package.map(str::to_owned),
    }
}

fn focus(left: i64) -> AndroidRunnerScreenReaderFocus {
    focus_in(left, "A", None)
}

fn phrase() -> ScreenReaderUtterance {
    ScreenReaderUtterance::new("Save, button", UNIX_EPOCH, ScreenReaderSpeechMark::new(1))
}

fn entries(json: &str) -> Vec<AndroidRunnerScreenReaderEntry> {
    serde_json::from_str(json).unwrap()
}

fn at(milliseconds: u64) -> SystemTime {
    UNIX_EPOCH + Duration::from_millis(milliseconds)
}

#[test]
fn a_speech_timeout_after_dispatch_does_not_invite_another_command() {
    let timeout = TrailError::new(TrailErrorCode::Timeout, "Timed out")
        .retryable(true)
        .detail("operation", "android-runner-screen-reader-events");

    let error = after_dispatch(Err(timeout)).unwrap_err();

    let expected = TrailError::new(
        TrailErrorCode::ActionOutcomeUnknown,
        "The TalkBack command was sent, but its result could not be confirmed.",
    )
    .detail("operation", "android-runner-screen-reader-events")
    .cause(TrailErrorCode::Timeout);
    assert_eq!(error, expected);
}

#[test]
fn a_focus_from_another_app_cannot_borrow_an_element_with_the_same_bounds() {
    let rect = ScreenRect::new(0.0, 0.0, 100.0, 50.0).unwrap();
    let node = |index: usize, application: &str| {
        AccessibilityNode::new(AccessibilityNodeInit {
            index,
            depth: index,
            frame_in_screen_points: Some(rect),
            application_id: Some(application.to_owned()),
            ..AccessibilityNodeInit::default()
        })
        .unwrap()
    };
    let geometry =
        ScreenGeometry::new(rect, Some(ScreenPixelSize::new(100, 50).unwrap()), 1.0, None, None, None).unwrap();
    let tree = AccessibilityTreePayload::new(
        geometry,
        vec![node(0, "com.example.dialog"), node(1, "com.example.app")],
        Some("com.example.app".to_owned()),
        None,
        None,
    )
    .unwrap();

    let old = focus_in(0, "A", Some("com.example.previous"));
    let dialog = focus_in(0, "A", Some("com.example.dialog"));

    assert_eq!(cursor(&old, &tree), None);
    assert_eq!(cursor(&dialog, &tree).and_then(|cursor| cursor.element_id), Some("e0".to_owned()));
}

#[test]
fn nothing_changed_is_no_effect() {
    let same = focus(0);

    assert_eq!(effect(Some(&same), Some(&same), false, &[]), ScreenReaderCommandEffect::None);
    assert_eq!(effect(None, None, false, &[]), ScreenReaderCommandEffect::None);
}

#[test]
fn another_element_under_the_focus_is_a_move_with_or_without_speech() {
    let moved = effect(Some(&focus(0)), Some(&focus(200)), false, &[phrase()]);

    assert_eq!(moved, ScreenReaderCommandEffect::FocusMoved);
    assert_eq!(effect(None, Some(&focus(0)), false, &[]), ScreenReaderCommandEffect::FocusMoved);
}

#[test]
fn an_item_that_opened_another_screen_is_an_effect_before_any_speech() {
    let same = focus(0);

    assert_eq!(effect(Some(&same), Some(&same), true, &[]), ScreenReaderCommandEffect::ScreenChanged);
    assert_eq!(effect(Some(&same), Some(&focus(200)), true, &[]), ScreenReaderCommandEffect::FocusMoved);
}

#[test]
fn commands_that_may_open_a_screen_wait_longer_for_the_first_phrase() {
    assert_eq!(speech_wait(Command::Activate), Duration::from_millis(3_000));
    assert_eq!(speech_wait(Command::Escape), Duration::from_millis(3_000));
    assert_eq!(speech_wait(Command::Next), Duration::from_millis(1_000));
}

#[test]
fn an_element_whose_text_changed_only_spoke() {
    let before = focus_in(0, "Off", None);
    let after = focus_in(0, "On", None);

    assert_eq!(effect(Some(&before), Some(&after), false, &[phrase()]), ScreenReaderCommandEffect::Spoke);
}

#[test]
fn each_keymap_picks_its_own_chord_and_enhanced_escape_is_the_system_back() {
    use AndroidTalkBackKeymap::{Enhanced, Standard};
    let path = |command, keymap| talkback_path(command, keymap).unwrap();
    let chord = TalkBackCommandPath::Shortcut;

    assert_eq!(path(Command::Activate, Standard), chord(Shortcut::ACTIVATE));
    assert_eq!(path(Command::Activate, Enhanced), chord(Shortcut::ENHANCED_ACTIVATE));
    assert_eq!(path(Command::Next, Enhanced), chord(Shortcut::ENHANCED_NEXT));
    assert_eq!(path(Command::Escape, Standard), chord(Shortcut::BACK));
    assert_eq!(path(Command::Escape, Enhanced), TalkBackCommandPath::SystemBack);
    assert!(!matches!(path(Command::ScrollDown, Enhanced), TalkBackCommandPath::Shortcut(_)));
}

#[test]
fn the_voice_can_begin_after_talkback_requested_a_phrase() {
    let entries = entries(
        r#"[{"mark":1,"kind":"utterance","text":"Save, button","timeMs":1700000000250,
             "interrupted":false,"startTimeMs":1700000000500,"endTimeMs":1700000001100}]"#,
    );

    let utterance = utterances(&entries).remove(0);

    assert_eq!(utterance.timestamp, at(1_700_000_000_250));
    assert_eq!(utterance.started_at, Some(at(1_700_000_000_500)));
    assert_eq!(utterance.ended_at, Some(at(1_700_000_001_100)));
    assert_eq!(utterance.interrupted, Some(false));
    assert!(utterance.is_settled());
}

#[test]
fn a_phrase_still_being_said_has_begun_but_has_no_end() {
    let entries = entries(
        r#"[{"mark":2,"kind":"utterance","text":"Settings","timeMs":1700000000000,"startTimeMs":1700000000000}]"#,
    );

    let utterance = utterances(&entries).remove(0);

    assert_eq!(utterance.started_at, Some(at(1_700_000_000_000)));
    assert_eq!(utterance.ended_at, None);
    assert_eq!(utterance.interrupted, None);
    assert!(!utterance.is_settled());
}

#[test]
fn a_phrase_dropped_in_the_queue_has_no_playback_times() {
    let entries = entries(r#"[{"mark":2,"kind":"utterance","text":"Settings","timeMs":200,"interrupted":true}]"#);

    let phrase = utterances(&entries).remove(0);

    assert_eq!((phrase.started_at, phrase.ended_at), (None, None));
    assert!(phrase.is_settled());
}

#[test]
fn a_cut_hint_followed_by_a_new_group_waits_for_the_replacement() {
    let entries = entries(
        r#"[{"mark":45,"kind":"utterance","text":"Hint","timeMs":100,"group":"a","interrupted":true},
            {"mark":46,"kind":"utterance","text":"Item","timeMs":300,"group":"b","interrupted":false},
            {"mark":47,"kind":"utterance","text":"Button","timeMs":600,"group":"b"}]"#,
    );
    let spoken: Vec<&AndroidRunnerScreenReaderEntry> = entries.iter().collect();

    assert_eq!(feedback(&spoken), TalkBackFeedback::Speaking);
    assert_eq!(feedback(&spoken[..2]), TalkBackFeedback::Ended(46));
}

#[test]
fn a_later_group_does_not_extend_a_complete_receipt() {
    let entries = entries(
        r#"[{"mark":1,"kind":"utterance","text":"Item","timeMs":100,"group":"a","interrupted":false},
            {"mark":2,"kind":"utterance","text":"Hint","timeMs":300,"group":"b"}]"#,
    );
    let spoken: Vec<&AndroidRunnerScreenReaderEntry> = entries.iter().collect();

    assert_eq!(feedback(&spoken), TalkBackFeedback::FollowedByAnotherGroup);
}
