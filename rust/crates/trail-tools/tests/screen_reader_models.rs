//! The command family, operation identifiers and wire forms of the screen reader.

mod support;

use std::time::{Duration, UNIX_EPOCH};

use support::*;
use trail_runtime::{NormalizedPoint, ScreenReaderKind};
use trail_tools::*;

#[test]
fn the_command_family_is_stable() {
    let commands: Vec<&str> = ScreenReaderCommand::ALL.iter().map(|c| c.as_str()).collect();
    assert_eq!(
        commands,
        [
            "next",
            "previous",
            "first",
            "last",
            "activate",
            "longPress",
            "rotorNext",
            "rotorPrevious",
            "rotorDown",
            "rotorUp",
            "scrollUp",
            "scrollDown",
            "scrollLeft",
            "scrollRight",
            "escape",
            "magicTap",
        ]
    );
    let readers = serde_json::to_value([ScreenReaderKind::VoiceOver, ScreenReaderKind::TalkBack]);
    assert_eq!(readers.unwrap(), serde_json::json!(["voiceOver", "talkBack"]));
}

#[test]
fn command_operations_round_trip_through_their_identifiers() {
    for &command in ScreenReaderCommand::ALL {
        let id = ScreenReaderOperation::command(command);
        assert_eq!(id, format!("command.{}", command.as_str()));
        assert_eq!(ScreenReaderOperation::command_named(&id), Some(command));
    }
    assert_eq!(
        ScreenReaderOperation::command_named("command.readFromTop"),
        None
    );
    assert_eq!(
        ScreenReaderOperation::command_named(ScreenReaderOperation::CURSOR_MOVE),
        None
    );
}

#[test]
fn cursor_targets_encode_with_an_explicit_kind() {
    let element = ScreenReaderCursorTarget::Element {
        id: "accessibility.announce.now".to_owned(),
    };
    let point = ScreenReaderCursorTarget::Point(NormalizedPoint::new(0.25, 0.75).unwrap());
    for target in [&element, &point] {
        let data = serde_json::to_string(target).unwrap();
        let decoded: ScreenReaderCursorTarget = serde_json::from_str(&data).unwrap();
        assert_eq!(&decoded, target);
    }
    let object = serde_json::to_value(&element).unwrap();
    assert_eq!(object["kind"], "element");
    assert_eq!(object["elementID"], "accessibility.announce.now");

    let empty = r#"{"kind":"element","elementID":""}"#;
    assert!(serde_json::from_str::<ScreenReaderCursorTarget>(empty).is_err());
}

#[test]
fn speech_marks_encode_as_plain_numbers_and_unknown_fields_are_omitted() {
    let said = UNIX_EPOCH + Duration::from_secs(1_000);
    let utterance = ScreenReaderUtterance {
        group: text("talkback_3"),
        ..ScreenReaderUtterance::new(
            "Trail announcement: saved",
            said,
            ScreenReaderSpeechMark::new(7),
        )
    };
    let object = serde_json::to_value(&utterance).unwrap();
    assert_eq!(object["mark"], 7);
    assert_eq!(object["group"], "talkback_3");
    assert!(object.get("interrupted").is_none());
    assert!(object.get("origin").is_none());
    let decoded: ScreenReaderUtterance = serde_json::from_value(object).unwrap();
    assert_eq!(decoded, utterance);

    let with_origin = ScreenReaderUtterance {
        origin: Some(ScreenReaderUtteranceOrigin::Announcement),
        ..ScreenReaderUtterance::new("saved", said, ScreenReaderSpeechMark::new(8))
    };
    let object = serde_json::to_value(&with_origin).unwrap();
    assert_eq!(object["origin"], "announcement");
    let decoded: ScreenReaderUtterance = serde_json::from_value(object).unwrap();
    assert_eq!(decoded, with_origin);
}
