//! The platform-neutral journal of the `vot` log, fed directly (no device, no simulator).

use std::time::{Duration, SystemTime, UNIX_EPOCH};

use trail_base::ContinuousRuntimeClock;
use trail_ios_shared::{
    VoiceOverAnnouncement, VoiceOverCursor, VoiceOverFrame, VoiceOverLogEntry, VoiceOverLogJournal, VoiceOverOrigin,
    VoiceOverOrigin::{Announcement, Element, System},
    VoiceOverPhrase, VoiceOverReceiptWait,
};

const SPEECH: &str = "SEND req:[0x7c6d113c60] OutputRequest:\nAction: 'Sound'\nAction: 'Heading'";
const ONE: &str = "SEND req:[0x1] OutputRequest:\nAction: 'Hello'";
const NEXT: &str = "SEND req:[0x2] OutputRequest:\nAction: 'Next'";
const CURSOR: &str = "Will set element: VOTElement 0x7c6c6aa000 { <AXUIElement: 0x7c6ca15740> } Sound {{170.66666666666666, 70.666666666666657}, {51.333333333333343, 20.666666666666671}} com.trail.sample.nativeios";

fn time() -> SystemTime {
    UNIX_EPOCH + Duration::from_secs(1_700_000_000)
}

fn at(millis: u64) -> SystemTime {
    time() + Duration::from_millis(millis)
}

fn note(text: &str) -> String {
    format!(
        "VoiceOver Received note: Announcement. Data:{{\n    data = \"{text}\";\n    pid = 1621;\n    processName = \"Sample\";\n    senderPid = 1621;\n}}"
    )
}

/// The simulator's note carries no `processName`.
fn simulator_note(text: &str) -> String {
    format!("VoiceOver Received note: Announcement. Data:{{\n    data = \"{text}\";\n    pid = 812;\n}}")
}

fn run_item(id: &str) -> String {
    format!("Run Item => Utterance [ id: {id}, voice: <nil>, priority: 0, behavior: stop, isoBehavior: replace]")
}

fn completed(id: &str) -> String {
    format!("Completed utterance with id {id}")
}

fn stopped(cut: bool) -> String {
    format!("Stopping audio queue, canceling {} pending buffers", u8::from(cut))
}

fn feed(journal: &VoiceOverLogJournal, message: &str, when: SystemTime) {
    journal.ingest(&[VoiceOverLogEntry::new(message, when)]);
}

fn timed_journal<S: AsRef<str>>(lines: &[(S, u64)]) -> VoiceOverLogJournal {
    let journal = VoiceOverLogJournal::new("test");
    let entries: Vec<VoiceOverLogEntry> =
        lines.iter().map(|(line, millis)| VoiceOverLogEntry::new(line.as_ref(), at(*millis))).collect();
    journal.ingest(&entries);
    journal.publish_held();
    journal
}

fn fed<S: AsRef<str>>(lines: &[S]) -> VoiceOverLogJournal {
    timed_journal(&lines.iter().map(|line| (line.as_ref(), 0)).collect::<Vec<_>>())
}

fn timed<S: AsRef<str>>(lines: &[(S, u64)]) -> Vec<VoiceOverPhrase> {
    timed_journal(lines).speech(None).0
}

fn origins<S: AsRef<str>>(lines: &[S]) -> Vec<VoiceOverOrigin> {
    fed(lines).speech(None).0.iter().map(|phrase| phrase.origin).collect()
}

fn timed_origins<S: AsRef<str>>(lines: &[(S, u64)]) -> Vec<VoiceOverOrigin> {
    timed(lines).iter().map(|phrase| phrase.origin).collect()
}

fn texts(phrases: &[VoiceOverPhrase]) -> Vec<&str> {
    phrases.iter().map(|phrase| phrase.text.as_str()).collect()
}

#[tokio::test]
async fn two_batches_become_phrases_with_increasing_marks_and_one_request_per_utterance() {
    let journal = VoiceOverLogJournal::new("test");
    feed(&journal, SPEECH, time());
    journal.publish_held();
    feed(&journal, "SEND req:[0x7c6d113c60] OutputRequest:\nAction: 'Button, it's on'", time());
    journal.publish_held();
    let (phrases, next) = journal.speech(None);
    assert_eq!(
        phrases,
        [
            VoiceOverPhrase::new("Sound", time(), 1, 1),
            VoiceOverPhrase::new("Heading", time(), 2, 1),
            VoiceOverPhrase::new("Button, it's on", time(), 3, 2),
        ]
    );
    assert_eq!(next, 3);
}

#[tokio::test]
async fn speech_after_a_cursor_line_is_element() {
    assert_eq!(origins(&[CURSOR, ONE]), [Element]);
}

#[tokio::test]
async fn speech_after_an_announcement_note_is_announcement() {
    assert_eq!(origins(&[&note("saved"), ONE]), [Announcement]);
}

#[tokio::test]
async fn a_burst_of_two_notes_then_two_speeches_is_announcement_twice() {
    assert_eq!(origins(&[&note("a"), &note("b"), ONE, ONE]), [Announcement, Announcement]);
}

#[tokio::test]
async fn speech_with_neither_is_system_and_a_cursor_is_spent_by_one_speech() {
    assert_eq!(origins(&[ONE]), [System]);
    assert_eq!(origins(&[CURSOR, ONE, ONE]), [Element, System]);
}

#[tokio::test]
async fn speech_logged_just_before_its_cursor_line_is_element_too() {
    assert_eq!(timed_origins(&[(SPEECH, 0), (CURSOR, 1)]), [Element, Element]);
}

#[tokio::test]
async fn a_speech_with_no_cursor_yet_is_held_until_its_cursor_comes() {
    let journal = VoiceOverLogJournal::new("test");
    feed(&journal, ONE, time());
    assert_eq!(journal.speech(None), (Vec::new(), 0));
    feed(&journal, CURSOR, at(10));
    assert_eq!(journal.speech(None).0.iter().map(|phrase| phrase.origin).collect::<Vec<_>>(), [Element]);
}

#[tokio::test]
async fn a_held_speech_with_no_cursor_is_published_as_the_readers_own_after_the_window() {
    let journal = VoiceOverLogJournal::new("test");
    let mut changes = journal.changes();
    feed(&journal, ONE, time());
    // The deadline signals when it publishes the held speech; no other line arrives to settle it.
    while changes.next().await.is_some() {
        if !journal.speech(None).0.is_empty() {
            break;
        }
    }
    assert_eq!(journal.speech(None).0.iter().map(|phrase| phrase.origin).collect::<Vec<_>>(), [System]);
}

#[tokio::test]
async fn an_announcement_note_whose_speech_never_came_does_not_label_later_speech() {
    assert_eq!(timed_origins(&[(note("lost").as_str(), 0), (ONE, 5_000)]), [System]);
}

#[tokio::test]
async fn an_announcement_takes_a_pending_cursors_turn_away() {
    let note = note("x");
    let lines = [(CURSOR, 0), (note.as_str(), 100), (ONE, 120), (ONE, 500)];
    assert_eq!(timed_origins(&lines), [Announcement, System]);
}

#[tokio::test]
async fn a_touchs_cursor_line_comes_before_its_speech_and_still_makes_it_an_elements() {
    assert_eq!(timed_origins(&[(CURSOR, 0), (ONE, 530)]), [Element]);
}

#[tokio::test]
async fn a_cursor_line_far_from_the_speech_does_not_make_it_an_elements() {
    assert_eq!(timed_origins(&[(CURSOR, 0), (ONE, 1_500)]), [System]);
    assert_eq!(timed_origins(&[(ONE, 0), (CURSOR, 200)]), [System]);
    // A cursor left over from long ago is not spent by a later speech, and the next focus pairs as usual.
    assert_eq!(timed_origins(&[(CURSOR, 0), (ONE, 1_500), (ONE, 2_500), (CURSOR, 2_510)]), [System, Element]);
}

#[tokio::test]
async fn cursor_then_announcement_then_speech_is_announcement() {
    assert_eq!(origins(&[CURSOR, &note("x"), ONE]), [Announcement]);
}

#[tokio::test]
async fn the_cursor_comes_from_a_will_set_element_line_and_is_not_speech() {
    let journal = fed(&[CURSOR]);
    assert_eq!(
        journal.cursor(),
        Some(VoiceOverCursor {
            label: Some("Sound".to_owned()),
            frame: VoiceOverFrame {
                x: 170.666_666_666_666_66,
                y: 70.666_666_666_666_66,
                width: 51.333_333_333_333_34,
                height: 20.666_666_666_666_67,
            },
            bundle_id: Some("com.trail.sample.nativeios".to_owned()),
            time: time(),
        })
    );
    assert!(journal.speech(None).0.is_empty());
}

#[tokio::test]
async fn speech_since_pages_by_mark_and_never_lowers_a_mark_from_the_future() {
    let journal = fed(&[SPEECH]);
    let (phrases, next) = journal.speech(Some(1));
    assert_eq!(texts(&phrases), ["Heading"]);
    assert_eq!(next, 2);
    assert_eq!(journal.speech(Some(next)), (Vec::new(), 2));
    assert_eq!(journal.speech(Some(9)), (Vec::new(), 9));
}

#[tokio::test]
async fn announcements_get_their_own_marks_and_ring_apart_from_speech() {
    let journal = fed(&[note("saved").as_str(), SPEECH, simulator_note("sent").as_str()]);
    let announcement = |text: &str, mark, pid, name: Option<&str>| VoiceOverAnnouncement {
        text: text.to_owned(),
        time: time(),
        mark,
        pid: Some(pid),
        process_name: name.map(str::to_owned),
    };
    assert_eq!(
        journal.announcements(None),
        (vec![announcement("saved", 1, 1621, Some("Sample")), announcement("sent", 2, 812, None)], 2)
    );
    let (speech, next) = journal.speech(None);
    assert_eq!(texts(&speech), ["Sound", "Heading"]);
    assert_eq!(next, 2);
    let after_first: Vec<String> = journal.announcements(Some(1)).0.into_iter().map(|item| item.text).collect();
    assert_eq!(after_first, ["sent"]);
    assert_eq!(journal.announcements(Some(9)), (Vec::new(), 9));
}

#[tokio::test]
async fn the_announcement_ring_keeps_the_last_256() {
    let lines: Vec<String> = (1..=300).map(|index| note(&format!("a{index}"))).collect();
    let (items, next) = fed(&lines).announcements(None);
    assert_eq!(next, 300);
    assert_eq!(items.len(), 256);
    assert_eq!(items[0].mark, 45);
    assert_eq!(items[255].text, "a300");
}

#[tokio::test]
async fn a_request_said_to_its_end_gets_when_the_voice_began_and_ended_on_every_phrase() {
    let phrases = timed(&[(SPEECH.to_owned(), 0), (run_item("DOLEpZ"), 169), (stopped(false), 800)]);
    let said = |text: &str, mark| {
        let mut phrase = VoiceOverPhrase::new(text, time(), mark, 1);
        phrase.started_at = Some(at(169));
        phrase.ended_at = Some(at(800));
        phrase.interrupted = Some(false);
        phrase
    };
    assert_eq!(phrases, [said("Sound", 1), said("Heading", 2)]);
}

fn started(phrases: &[VoiceOverPhrase]) -> Vec<Option<SystemTime>> {
    phrases.iter().map(|phrase| phrase.started_at).collect()
}

fn ended(phrases: &[VoiceOverPhrase]) -> Vec<Option<SystemTime>> {
    phrases.iter().map(|phrase| phrase.ended_at).collect()
}

fn interrupted(phrases: &[VoiceOverPhrase]) -> Vec<Option<bool>> {
    phrases.iter().map(|phrase| phrase.interrupted).collect()
}

#[tokio::test]
async fn a_request_said_to_its_end_ends_where_the_voice_completed_it() {
    let phrases = timed(&[
        (ONE.to_owned(), 0),
        (run_item("aaa"), 100),
        (completed("aaa"), 1_500),
        (NEXT.to_owned(), 9_000),
        (run_item("bbb"), 9_100),
    ]);
    assert_eq!(started(&phrases), [Some(at(100)), Some(at(9_100))]);
    assert_eq!(ended(&phrases), [Some(at(1_500)), None]);
    assert_eq!(interrupted(&phrases), [Some(false), None]);
}

#[tokio::test]
async fn a_cut_request_stays_cut_when_the_voice_completes_it_after() {
    let phrases = timed(&[
        (ONE.to_owned(), 0),
        (run_item("aaa"), 100),
        (stopped(true), 500),
        (NEXT.to_owned(), 510),
        (run_item("bbb"), 520),
        (completed("aaa"), 530),
        (completed("bbb"), 2_000),
    ]);
    assert_eq!(ended(&phrases), [Some(at(500)), Some(at(2_000))]);
    assert_eq!(interrupted(&phrases), [Some(true), Some(false)]);
}

#[tokio::test]
async fn a_request_cut_short_by_the_next_one_is_interrupted_where_the_voice_stopped() {
    let phrases = timed(&[
        (ONE.to_owned(), 0),
        (run_item("DOLEpZ"), 170),
        (stopped(true), 227),
        (NEXT.to_owned(), 240),
        (run_item("DOLEpZ"), 245),
    ]);
    assert_eq!(interrupted(&phrases), [Some(true), None]);
    assert_eq!(ended(&phrases), [Some(at(227)), None]);
    assert_eq!(started(&phrases), [Some(at(170)), Some(at(245))]);
}

#[tokio::test]
async fn a_request_replaced_before_the_voice_began_is_interrupted_and_never_started() {
    let phrases = timed(&[(ONE.to_owned(), 0), (NEXT.to_owned(), 10), (run_item("DOLEpZ"), 20), (stopped(false), 300)]);
    assert_eq!(started(&phrases), [None, Some(at(20))]);
    assert_eq!(interrupted(&phrases), [Some(true), Some(false)]);
    assert_eq!(ended(&phrases), [None, Some(at(300))]);
}

#[tokio::test]
async fn a_voice_that_begins_while_another_is_speaking_cuts_it_there() {
    let phrases = timed(&[
        (ONE.to_owned(), 0),
        (run_item("DOLEpZ"), 100),
        (NEXT.to_owned(), 200),
        (run_item("DOLEpZ"), 210),
        (stopped(false), 500),
    ]);
    assert_eq!(started(&phrases), [Some(at(100)), Some(at(210))]);
    assert_eq!(ended(&phrases), [Some(at(210)), Some(at(500))]);
    assert_eq!(interrupted(&phrases), [Some(true), Some(false)]);
}

#[tokio::test]
async fn a_stop_with_no_voice_and_a_start_with_no_request_change_nothing() {
    let phrases = timed(&[(stopped(false), 0), (run_item("DOLEpZ"), 10), (ONE.to_owned(), 20)]);
    assert_eq!(phrases, [VoiceOverPhrase::new("Hello", at(20), 1, 1)]);
}

#[tokio::test]
async fn the_voice_timing_reaches_the_utterance() {
    let phrases = timed(&[(ONE.to_owned(), 0), (run_item("DOLEpZ"), 100), (stopped(true), 200)]);
    let utterance = phrases[0].screen_reader_utterance();
    assert_eq!(utterance.started_at, Some(at(100)));
    assert_eq!(utterance.ended_at, Some(at(200)));
    assert_eq!(utterance.interrupted, Some(true));
    assert!(utterance.is_settled());
}

#[tokio::test]
async fn the_phrase_ring_keeps_the_last_512() {
    let lines: Vec<String> =
        (1..=600).map(|index| format!("SEND req:[0x1] OutputRequest:\nAction: 'p{index}'")).collect();
    let (phrases, next) = fed(&lines).speech(None);
    assert_eq!(next, 600);
    assert_eq!(phrases.len(), 512);
    assert_eq!(phrases[0].mark, 89);
    assert_eq!(phrases[511].text, "p600");
}

#[tokio::test]
async fn twenty_unrecognized_lines_before_any_recognized_one_make_the_format_unknown() {
    let journal = fed(&["SEND req:[0x1] OutputRequest:"; 20]);
    assert!(journal.is_format_unknown());
    // Nothing more is journaled once the format is unknown.
    feed(&journal, SPEECH, time());
    journal.publish_held();
    assert!(journal.speech(None).0.is_empty());
}

#[tokio::test]
async fn unrecognized_lines_after_a_recognized_one_do_not_make_the_format_unknown() {
    let mut lines = vec![SPEECH];
    lines.extend(["SEND req:[0x1] OutputRequest:"; 30]);
    let journal = fed(&lines);
    assert!(!journal.is_format_unknown());
    assert_eq!(journal.speech(None).0.len(), 2);
}

#[tokio::test]
async fn a_batch_that_changed_something_signals_once_and_finish_ends_the_stream() {
    let journal = VoiceOverLogJournal::new("test");
    let mut changes = journal.changes();
    journal.ingest(&[VoiceOverLogEntry::new(SPEECH, time()), VoiceOverLogEntry::new(CURSOR, time())]);
    journal.publish_held();
    assert!(changes.next().await.is_some());
    journal.source_ended();
    assert!(changes.next().await.is_some());
    journal.finish();
    assert!(changes.next().await.is_none());
    assert!(journal.changes().next().await.is_none());
}

#[tokio::test]
async fn the_receipt_wait_returns_the_phrases_once_voice_over_is_quiet() {
    let journal = VoiceOverLogJournal::new("test");
    let signals = journal.changes();
    let since = journal.speech(None).1;
    let clock = ContinuousRuntimeClock;
    let waited = VoiceOverReceiptWait::await_speech(
        since,
        Duration::from_secs(5),
        Duration::from_millis(50),
        &journal,
        signals,
        &clock,
    );
    let speak = async {
        feed(&journal, SPEECH, time());
        journal.publish_held();
    };
    let (phrases, ()) = tokio::join!(waited, speak);
    assert_eq!(texts(&phrases), ["Sound", "Heading"]);
}
