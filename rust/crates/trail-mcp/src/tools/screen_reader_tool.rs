//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::values::*;
use serde_json::Value;

pub(crate) fn get_screen_reader() -> Tool {
    Tool {
        name: "get_screen_reader".into(),
        title: "Get screen reader".into(),
        description: "The device's screen reader (VoiceOver/TalkBack): status (on, which, speech rate in the reader's own scale, caption panel), or read cursor (element under its focus), speech (what it said; phrases of one piece of feedback share a group) or announcements (what the app asked it to say) since a mark; read again from next.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("status"))], &["operation"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("read")),("read", schema::enumeration(&values::<ScreenReaderReadKind>())),("since", schema::integer_range(Some(0), None))], &["operation","read"])]),
        annotations: support::read_only_annotations("Get screen reader"),
        output_schema: Some(schema::root_any_of(vec![schema::object(&[("captionPanel", schema::boolean()),("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("sessionId", schema::string()),("speechRate", speech_rate_schema()),("state", common::screen_reader_state())], &["deviceId","sessionId","generation","metadata","state"]),schema::object(&[("announcements", schema::array(schema::object(&[("applicationId", schema::string()),("kind", schema::string()),("mark", schema::integer_range(Some(0), None)),("priority", schema::string()),("text", schema::string()),("timestamp", schema::string())], &["text","kind","timestamp","mark"]))),("cursor", cursor_schema()),("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("next", schema::integer_range(Some(0), None)),("read", schema::enumeration(&values::<ScreenReaderReadKind>())),("sessionId", schema::string()),("utterances", utterances_schema())], &["deviceId","sessionId","generation","metadata","read"])])),
        meta: None,
    }
}

pub(crate) fn set_screen_reader() -> Tool {
    Tool {
        name: "set_screen_reader".into(),
        title: "Set screen reader".into(),
        description: "set turns the device's screen reader on or off with `enabled` (Trail never does it by itself; off restores what Trail changed). rate sets its speech rate (`value` in the reader's scale: VoiceOver percent of its slider 0-100, 50 default; TalkBack multiplier, 1 normal; never restored on off). captionPanel shows or hides the reader's on-screen caption panel with `enabled` (VoiceOver on the iOS Simulator; never restored on off). With the reader on, tap and the other gestures are the reader's: a tap focuses, a double tap activates; scroll still scrolls.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("deviceId", support::device_id_schema()),("enabled", schema::described_boolean("true turns the screen reader on, false turns it off.")),("operation", schema::constant_string("set"))], &["operation","enabled"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("rate")),("value", schema::number())], &["operation","value"]),schema::object(&[("deviceId", support::device_id_schema()),("enabled", schema::described_boolean("true shows the caption panel, false hides it.")),("operation", schema::constant_string("captionPanel"))], &["operation","enabled"])]),
        annotations: support::mutating_annotations("Set screen reader", false, true),
        output_schema: Some(schema::root_object(&[("captionPanel", schema::boolean()),("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("sessionId", schema::string()),("speechRate", speech_rate_schema()),("state", common::screen_reader_state())], &["deviceId","sessionId","generation","metadata","state"])),
        meta: None,
    }
}

pub(crate) fn perform_screen_reader_action() -> Tool {
    Tool {
        name: "perform_screen_reader_action".into(),
        title: "Drive screen reader".into(),
        description: "Runs one screen reader command (do: next, previous, first, last, activate, longPress, rotorNext, rotorPrevious, rotorDown, rotorUp, scrollUp/Down/Left/Right, escape, magicTap) or moves its cursor (move: elementId or x,y). The reader must be on: see set_screen_reader.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("command", command_schema()),("deviceId", support::device_id_schema()),("operation", schema::constant_string("do"))], &["operation","command"]),schema::object(&[("deviceId", support::device_id_schema()),("elementId", schema::described_string("Tree id (e12) or accessibility identifier.")),("operation", schema::constant_string("move")),("x", schema::number_range(Some(0.0), Some(1.0))),("y", schema::number_range(Some(0.0), Some(1.0)))], &["operation"])]),
        annotations: support::mutating_annotations("Drive screen reader", false, false),
        output_schema: Some(schema::root_object(&[("command", command_schema()),("cursor", cursor_schema()),("deviceId", schema::string()),("effect", schema::enumeration(&values::<ScreenReaderCommandEffect>())),("elapsedMs", schema::number_range(Some(0.0), None)),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("path", schema::string()),("sessionId", schema::string()),("utterances", utterances_schema())], &["deviceId","sessionId","generation","metadata","path","utterances","elapsedMs"])),
        meta: None,
    }
}

fn speech_rate_schema() -> Value {
    schema::object(
        &[
            ("defaultValue", schema::number()),
            ("maximum", schema::number()),
            ("minimum", schema::number()),
            (
                "scale",
                schema::enumeration(&values::<ScreenReaderSpeechRateScale>()),
            ),
            ("step", schema::number()),
            ("value", schema::number()),
        ],
        &[
            "value",
            "scale",
            "minimum",
            "maximum",
            "step",
            "defaultValue",
        ],
    )
}

fn cursor_schema() -> Value {
    schema::object(
        &[
            ("applicationId", schema::string()),
            ("elementId", schema::string()),
            (
                "frame",
                schema::object(
                    &[
                        ("height", schema::number()),
                        ("width", schema::number()),
                        ("x", schema::number()),
                        ("y", schema::number()),
                    ],
                    &["x", "y", "width", "height"],
                ),
            ),
            ("label", schema::string()),
            ("rotor", schema::string()),
        ],
        &[],
    )
}

fn utterances_schema() -> Value {
    schema::array(schema::object(
        &[
            ("endedAt", schema::string()),
            ("group", schema::string()),
            ("interrupted", schema::boolean()),
            ("mark", schema::integer_range(Some(0), None)),
            (
                "origin",
                schema::enumeration(&values::<ScreenReaderUtteranceOrigin>()),
            ),
            ("startedAt", schema::string()),
            ("text", schema::string()),
            ("timestamp", schema::string()),
        ],
        &["text", "timestamp", "mark"],
    ))
}

fn command_schema() -> Value {
    schema::enumeration(&values::<ScreenReaderCommand>())
}
