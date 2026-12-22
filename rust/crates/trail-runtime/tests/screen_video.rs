//! Captions, the timeline file and how a video ends.

use std::sync::Arc;

use trail_runtime::*;

const SECOND: u64 = 1_000_000_000;

fn said(text: &str, t: u64) -> ScreenVideoEvent {
    let mut event = ScreenVideoEvent::new(t, ScreenVideoEventKind::Speech);
    event.speech = Some(ScreenVideoSpeech {
        text: text.to_owned(),
        ..ScreenVideoSpeech::default()
    });
    event
}

fn told(text: &str, t: u64, end: u64, cut: Option<bool>, group: Option<&str>) -> ScreenVideoEvent {
    let mut event = said(text, t);
    let speech = event.speech.as_mut().unwrap();
    speech.end_t = Some(end);
    speech.interrupted = cut;
    speech.group = group.map(str::to_owned);
    event
}

fn caption(text: &str, start: u64, end: u64, whole_end: Option<u64>) -> ScreenVideoCaption {
    ScreenVideoCaption {
        text: text.to_owned(),
        start,
        end,
        whole_end,
    }
}

fn captions(events: &[ScreenVideoEvent]) -> Vec<ScreenVideoCaption> {
    ScreenVideoCaptions::captions(events, 60 * SECOND)
}

#[test]
fn a_phrase_runs_from_when_the_voice_began_it_to_when_it_stopped() {
    assert_eq!(
        captions(&[told("Settings", 200_000_000, 900_000_000, None, None)]),
        [caption("Settings", 200_000_000, 900_000_000, None)]
    );
}

#[test]
fn the_phrases_of_one_piece_of_feedback_are_one_caption() {
    let events = [
        told("OK", SECOND, 2 * SECOND, None, Some("r1")),
        told("Button", SECOND, 2 * SECOND, None, Some("r1")),
        told("Cancel", 3 * SECOND, 4 * SECOND, None, Some("r2")),
    ];
    assert_eq!(
        captions(&events),
        [
            caption("OK, Button", SECOND, 2 * SECOND, None),
            caption("Cancel", 3 * SECOND, 4 * SECOND, None),
        ]
    );
}

#[test]
fn without_a_told_end_a_caption_runs_until_the_next_or_its_estimated_length() {
    let long = "A long sentence that takes a while to say";
    let events = [said(long, 0), said("Next", SECOND), said("Hi", 10 * SECOND)];
    let whole = 41 * ScreenVideoCaptions::ESTIMATED_NANOSECONDS_PER_CHARACTER;
    assert_eq!(
        captions(&events),
        [
            caption(long, 0, SECOND, Some(whole)),
            caption("Next", SECOND, 2 * SECOND, None),
            caption("Hi", 10 * SECOND, 11 * SECOND, None),
        ]
    );
}

#[test]
fn captions_never_overlap_and_never_run_past_the_end() {
    let events = [
        told("First", 0, 3 * SECOND, None, None),
        told("Second", 2 * SECOND, 6 * SECOND, None, None),
        said("After the end", 6 * SECOND),
    ];
    assert_eq!(
        ScreenVideoCaptions::captions(&events, 5 * SECOND),
        [
            caption("First", 0, 2 * SECOND, Some(3 * SECOND)),
            caption("Second", 2 * SECOND, 5 * SECOND, Some(6 * SECOND)),
        ]
    );
}

#[test]
fn a_phrase_that_ends_in_a_pause_is_followed_by_a_space() {
    let events = [
        told("Sign in to see more.", 0, SECOND, None, Some("r1")),
        told("Button", 0, SECOND, None, Some("r1")),
    ];
    assert_eq!(captions(&events)[0].text, "Sign in to see more. Button");
}

#[test]
fn a_phrase_cut_short_tells_its_whole_length_at_the_pace_of_the_longest_said() {
    let events = [
        // 10 characters in one second, timed together.
        told("12345", 0, SECOND, Some(false), Some("r1")),
        told("67890", 0, SECOND, Some(false), Some("r1")),
        // A short one is slower by the silence around it, and is not the pace.
        told("OK", SECOND, 2 * SECOND, Some(false), Some("r3")),
        // Cut: its own pace is not counted.
        told("12345678901234567890", 2 * SECOND, 3 * SECOND, Some(true), Some("r2")),
    ];
    assert_eq!(
        captions(&events),
        [
            caption("12345, 67890", 0, SECOND, None),
            caption("OK", SECOND, 2 * SECOND, None),
            caption("12345678901234567890", 2 * SECOND, 3 * SECOND, Some(4 * SECOND)),
        ]
    );
}

#[test]
fn a_cut_in_the_last_of_several_phrases_measures_only_that_one() {
    let end = 2 * SECOND + 500_000_000;
    let events = [
        told("1234567890", 0, SECOND, Some(false), Some("r1")),
        told("1234567890", 2 * SECOND, end, Some(true), Some("r1")),
    ];
    assert_eq!(
        captions(&events),
        [caption("1234567890, 1234567890", 0, end, Some(3 * SECOND))]
    );
}

#[test]
fn a_last_phrase_whose_end_nobody_told_keeps_the_caption_on() {
    let mut last = said("4 of 26", 2 * SECOND);
    last.speech.as_mut().unwrap().group = Some("r1".to_owned());
    let events = [told("Network", 0, SECOND, Some(false), Some("r1")), last];
    assert_eq!(
        captions(&events),
        [caption("Network, 4 of 26", 0, 3 * SECOND, None)]
    );
}

#[test]
fn with_nothing_said_to_its_end_a_cut_phrase_takes_the_estimated_pace() {
    let events = [told("12345678901234567890", 0, SECOND, Some(true), None)];
    assert_eq!(
        captions(&events)[0].whole_end,
        Some(20 * ScreenVideoCaptions::ESTIMATED_NANOSECONDS_PER_CHARACTER)
    );
}

#[test]
fn blank_phrases_and_events_that_are_not_speech_make_no_caption() {
    let events = [
        told("  ", 0, SECOND, None, None),
        ScreenVideoEvent::new(0, ScreenVideoEventKind::Action),
    ];
    assert!(captions(&events).is_empty());
}

#[test]
fn the_timeline_writes_one_sorted_line_per_event() {
    let path = std::env::temp_dir().join(format!("trail-timeline-{}.jsonl", std::process::id()));
    let timeline = ScreenVideoTimeline::new(&path, 100).unwrap();
    assert_eq!((timeline.offset(40), timeline.offset(140)), (0, 40));
    let mut event = ScreenVideoEvent::new(7, ScreenVideoEventKind::Fold);
    event.hinge_angle_degrees = Some(180.0);
    event.file = Some("a/b.mp4".to_owned());
    timeline.append(&event);
    timeline.close();
    timeline.append(&event);
    assert!(timeline.is_closed());
    let written = std::fs::read_to_string(&path).unwrap();
    std::fs::remove_file(&path).unwrap();
    assert_eq!(
        written,
        "{\"file\":\"a/b.mp4\",\"hingeAngleDegrees\":180,\"kind\":\"fold\",\"t\":7}\n"
    );
    assert_eq!(
        serde_json::from_str::<ScreenVideoEvent>(&written).unwrap(),
        event
    );
}

#[test]
fn the_sound_of_a_video_keeps_its_wire_shape() {
    let cases = [
        (ScreenVideoSound::Off, r#"{"state":"off"}"#),
        (
            ScreenVideoSound::Unavailable(ScreenVideoSoundUnavailableReason::CaptureFailed),
            r#"{"state":"unavailable","reason":"capture_failed"}"#,
        ),
    ];
    for (sound, wire) in cases {
        assert_eq!(serde_json::to_string(&sound).unwrap(), wire);
        assert_eq!(serde_json::from_str::<ScreenVideoSound>(wire).unwrap(), sound);
    }
    let media: ScreenVideoMedia =
        serde_json::from_str(r#"{"segments":[],"durationNanoseconds":1}"#).unwrap();
    assert_eq!(media.sound, ScreenVideoSound::Off);
}

#[tokio::test]
async fn the_first_ending_of_a_video_is_the_one_everyone_hears() {
    let ending = Arc::new(ScreenVideoEnding::new());
    let waiting = tokio::spawn({
        let ending = ending.clone();
        async move { ending.value().await.is_none() }
    });
    ending.resolve(None);
    ending.resolve(Some(ScreenVideoTermination {
        error: trail_base::TrailError::new(trail_base::TrailErrorCode::Timeout, "late"),
        continuation: None,
    }));
    assert!(waiting.await.unwrap());
    assert!(ending.value().await.is_none());
}
