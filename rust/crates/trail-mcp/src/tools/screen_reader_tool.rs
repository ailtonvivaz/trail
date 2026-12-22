//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, ToolSplit, answer, operation, refuse};
use crate::values::*;
use serde::Deserialize;
use serde_json::Value;
use trail_api as api;
use trail_client_models::{
    NormalizedPoint, ScreenReaderCommandResult, ScreenReaderCursorTarget, ScreenReaderReadKind, ScreenReaderReadResult,
    ScreenReaderStateResult,
};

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
            ("scale", schema::enumeration(&values::<ScreenReaderSpeechRateScale>())),
            ("step", schema::number()),
            ("value", schema::number()),
        ],
        &["value", "scale", "minimum", "maximum", "step", "defaultValue"],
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
            ("origin", schema::enumeration(&values::<ScreenReaderUtteranceOrigin>())),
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

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.split("get_screen_reader", ToolSplit::of(&["status", "read"]), run);
    handlers.split("set_screen_reader", ToolSplit::of(&["set", "rate", "captionPanel"]), run);
    handlers.split("perform_screen_reader_action", ToolSplit::of(&["do", "move"]), run);
}

#[derive(Clone, Copy)]
enum Operation {
    Status,
    Read,
    Set,
    Command,
    Move,
    Rate,
    CaptionPanel,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    device_id: Option<String>,
    enabled: Option<bool>,
    read: Option<api::ScreenReaderReadKind>,
    since: Option<u64>,
    command: Option<api::ScreenReaderCommand>,
    element_id: Option<String>,
    x: Option<f64>,
    y: Option<f64>,
    value: Option<f64>,
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let (operation, keys) = operation(
        &arguments,
        &[
            ("status", Operation::Status, &["deviceId"]),
            ("set", Operation::Set, &["deviceId", "enabled"]),
            ("read", Operation::Read, &["deviceId", "read", "since"]),
            ("do", Operation::Command, &["deviceId", "command"]),
            ("move", Operation::Move, &["deviceId", "elementId", "x", "y"]),
            ("rate", Operation::Rate, &["deviceId", "value"]),
            ("captionPanel", Operation::CaptionPanel, &["deviceId", "enabled"]),
        ],
        "operation must be status, read, set, rate, captionPanel, do or move.",
    )?;
    let arguments: Arguments = decode(arguments, &keys)?;
    let device = context.device(arguments.device_id.as_deref())?;
    let client = &context.client;
    match operation {
        Operation::Status => told_state(&client.screen_reader_state(&device, None).await?),
        Operation::Set => told_state(&client.screen_reader_state(&device, arguments.enabled).await?),
        Operation::Rate => {
            let Some(value) = arguments.value else {
                return refuse("rate needs value, in the reader's scale (status shows it).");
            };
            told_state(&client.set_screen_reader_speech_rate(&device, value).await?)
        }
        Operation::CaptionPanel => {
            let Some(shown) = arguments.enabled else {
                return refuse("captionPanel needs enabled: true shows the panel, false hides it.");
            };
            told_state(&client.set_screen_reader_caption_panel(&device, shown).await?)
        }
        Operation::Read => {
            let Some(read) = arguments.read else {
                return refuse("read needs read: cursor, speech or announcements.");
            };
            let result = client.read_screen_reader(&device, read, arguments.since).await?;
            answer(&read_summary(&result), &result)
        }
        Operation::Command => {
            let Some(command) = arguments.command else {
                return refuse("do needs command.");
            };
            told_receipt(&client.perform_screen_reader_command(&device, command).await?)
        }
        Operation::Move => {
            let target = match (arguments.element_id, arguments.x, arguments.y) {
                (Some(id), None, None) => ScreenReaderCursorTarget::Element { id },
                (None, Some(x), Some(y)) => ScreenReaderCursorTarget::Point(NormalizedPoint::new(x, y)?),
                _ => return refuse("move needs elementId, or x and y."),
            };
            told_receipt(&client.move_screen_reader_cursor(&device, &target).await?)
        }
    }
}

fn told_state(result: &ScreenReaderStateResult) -> ToolAnswer {
    let mut text = result.state.summary();
    if let Some(rate) = &result.speech_rate {
        text += &format!(
            ", speech rate {} ({}-{}, default {})",
            rate.summary(),
            rate.with(rate.minimum).summary(),
            rate.with(rate.maximum).summary(),
            rate.with(rate.default_value).summary()
        );
    }
    if let Some(panel) = result.caption_panel {
        text += &format!(", caption panel {}", if panel { "on" } else { "off" });
    }
    answer(&(text + "."), result)
}

fn told_receipt(receipt: &ScreenReaderCommandResult) -> ToolAnswer {
    let command = receipt.command.as_ref().map_or("move", |command| command.as_str());
    let mut text = format!("{command} via {}", receipt.path.as_str());
    if let Some(label) = receipt.cursor.as_ref().and_then(|cursor| cursor.label.as_ref()) {
        text += &format!(", cursor: {label}");
    }
    if !receipt.utterances.is_empty() {
        let said: Vec<String> = receipt.utterances.iter().map(|utterance| utterance.summary_text()).collect();
        text += &format!(", said: {}", said.join(" | "));
    }
    text += ".";
    if let Some(warning) = receipt.no_effect_warning() {
        text += &format!(" Warning: {warning}");
    }
    answer(&text, receipt)
}

fn read_summary(result: &ScreenReaderReadResult) -> String {
    let next = result.next.unwrap_or(0);
    match result.read {
        ScreenReaderReadKind::Cursor => match result.cursor.as_ref().and_then(|cursor| cursor.label.as_ref()) {
            Some(label) => format!("Cursor on {label}."),
            None => "No element under the reader's focus.".to_owned(),
        },
        ScreenReaderReadKind::Speech => {
            format!("{} phrases; next {next}.", result.utterances.as_ref().map_or(0, Vec::len))
        }
        ScreenReaderReadKind::Announcements => {
            format!("{} announcements; next {next}.", result.announcements.as_ref().map_or(0, Vec::len))
        }
    }
}
