use std::collections::BTreeSet;
use std::time::{Duration, SystemTime};

use trail_ios_guest::IosSimulatorVoiceOverCursorAction;
use trail_ios_shared::{VoiceOverAnnouncement, VoiceOverOrigin, VoiceOverPhrase};
use trail_tools::{
    ApplicationAnnouncement, ScreenReaderCommand, ScreenReaderOperation, ScreenReaderSpeechMark,
    ScreenReaderSpeechRateScale, ScreenReaderUtterance, ScreenReaderUtteranceOrigin, ToolCapabilityStatus,
};

use crate::screen_reader::{
    VoiceOverCommandPath, screen_reader_availability, speech_rate, utterances, voice_over_command_names,
    voice_over_path,
};

#[test]
fn every_command_has_a_path_and_activate_is_the_elements_press() {
    use VoiceOverCommandPath::{CursorAction, ReaderCommand};
    assert_eq!(voice_over_path(ScreenReaderCommand::Next), ReaderCommand("MoveToNextElement"));
    assert_eq!(voice_over_path(ScreenReaderCommand::Activate), CursorAction(IosSimulatorVoiceOverCursorAction::Press));
    assert_eq!(voice_over_path(ScreenReaderCommand::LongPress), ReaderCommand("PerformLongPress"));
    assert_eq!(voice_over_path(ScreenReaderCommand::RotorDown), ReaderCommand("NextRotorItem"));
    let names: BTreeSet<String> = voice_over_command_names().into_iter().collect();
    assert_eq!(names.len(), ScreenReaderCommand::ALL.len() - 1);
}

#[test]
fn every_command_and_the_announcements_are_ready_and_the_stream_is_not_yet() {
    let availability = screen_reader_availability();
    let ready: BTreeSet<&str> = availability
        .operations
        .iter()
        .filter(|operation| operation.status == ToolCapabilityStatus::Ready)
        .map(|operation| operation.id.as_str())
        .collect();
    for command in ScreenReaderCommand::ALL {
        assert!(ready.contains(ScreenReaderOperation::command(*command).as_str()));
    }
    assert!(!ready.contains(ScreenReaderOperation::SPEECH_STREAM));
    assert!(ready.contains(ScreenReaderOperation::ANNOUNCEMENTS_READ));
}

#[test]
fn voice_overs_rate_is_the_percent_of_its_slider() {
    let rate = speech_rate(0.5);
    assert_eq!(rate.value, 50.0);
    assert_eq!(rate.scale, ScreenReaderSpeechRateScale::Percent);
    assert_eq!((rate.minimum, rate.maximum, rate.default_value), (0.0, 100.0, 50.0));
    assert_eq!(speech_rate(0.734).value, 73.0);
    assert!(rate.validate(100.0).is_ok());
    assert!(rate.validate(101.0).is_err());
    assert!(rate.validate(f64::NAN).is_err());
}

#[test]
fn phrases_map_to_utterances_with_the_request_as_group_and_the_full_text() {
    let time = SystemTime::UNIX_EPOCH + Duration::from_secs(1_700_000_000);
    let long = "word ".repeat(40);
    let cases = [
        (long.as_str(), 1, VoiceOverOrigin::Element, ScreenReaderUtteranceOrigin::Element),
        ("Saved", 2, VoiceOverOrigin::Announcement, ScreenReaderUtteranceOrigin::Announcement),
        ("Scroll", 3, VoiceOverOrigin::System, ScreenReaderUtteranceOrigin::System),
    ];
    let phrases: Vec<VoiceOverPhrase> = cases
        .iter()
        .map(|(text, number, origin, _)| VoiceOverPhrase {
            text: (*text).to_owned(),
            time,
            mark: *number,
            request: *number,
            origin: *origin,
            started_at: None,
            ended_at: None,
            interrupted: None,
        })
        .collect();
    let expected: Vec<ScreenReaderUtterance> = cases
        .iter()
        .map(|(text, number, _, origin)| ScreenReaderUtterance {
            text: (*text).to_owned(),
            timestamp: time,
            mark: ScreenReaderSpeechMark::new(*number),
            group: Some(format!("r{number}")),
            origin: Some(*origin),
            started_at: None,
            ended_at: None,
            interrupted: None,
        })
        .collect();
    assert_eq!(utterances(&phrases), expected);
}

#[test]
fn an_announcement_maps_without_an_application_id() {
    let time = SystemTime::UNIX_EPOCH + Duration::from_secs(1_700_000_000);
    let announcement =
        VoiceOverAnnouncement { text: "Saved".to_owned(), time, mark: 4, pid: Some(812), process_name: None };
    let mapped: ApplicationAnnouncement = announcement.application_announcement();
    assert_eq!(mapped.text, "Saved");
    assert_eq!(mapped.priority, None);
    assert_eq!(mapped.application_id, None);
    assert_eq!(mapped.timestamp, time);
    assert_eq!(mapped.mark, ScreenReaderSpeechMark::new(4));
}
