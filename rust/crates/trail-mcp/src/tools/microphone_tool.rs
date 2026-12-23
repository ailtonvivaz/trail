//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::{decode, reject_unknown_keys};
use crate::result::ToolFailure;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer, refuse, structured};
use serde::Deserialize;
use serde_json::{Value, json};
use trail_client_models::{MicrophonePreset, MicrophoneSelection, MicrophoneState};

pub(crate) fn get_microphone() -> Tool {
    Tool {
        name: "get_microphone".into(),
        title: "Read microphone".into(),
        description: "Lists the sources (file, speech, silence, and host for a real input), the inputs host can play and recent recordings. Only iOS Simulator needs Trail Microphone. If unsupportedReason is driverRequired, ask the user to run trail microphone driver install. For restartRequired, restore sound with stop_device (operation restart) after the user agrees.".into(),
        input_schema: schema::root_object(&[("deviceId", support::device_id_schema())], &[]),
        annotations: support::read_only_annotations("Read microphone"),
        output_schema: Some(schema::root_object(&[("applicationId", schema::string()),("audioDuration", schema::number()),("defaultInput", schema::string()),("deviceId", schema::string()),("history", history_schema()),("injecting", schema::boolean()),("input", schema::string()),("inputs", inputs_schema()),("level", schema::number_range(Some(0.0), Some(1.0))),("pending", schema::boolean()),("permission", schema::string()),("source", schema::string()),("supportedSources", schema::array(schema::string())),("unsupportedReason", schema::string())], &["deviceId","supportedSources","source","injecting","pending","permission","history","inputs"])),
        meta: None,
    }
}

pub(crate) fn set_microphone() -> Tool {
    Tool {
        name: "set_microphone".into(),
        title: "Set microphone".into(),
        description: "Chooses what the microphone of the entire simulator or emulator hears: a file, speech, silence, or host, a real input (input, an id from get_microphone; the default one without it). host carries the sound around the person and needs their yes: pass confirm: true only after they agreed. Each recording starts playback from the beginning. applicationId names the app under test. It still needs microphone permission. Use off to restore the previous input. Retry off if the source is releasing.".into(),
        input_schema: schema::root_object(&[("applicationId", schema::string()),("deviceId", support::device_id_schema()),("input", schema::described_string("For host, the id of the input to play.")),("language", schema::described_string("Speech language code, such as en-US.")),("loop", schema::boolean()),("path", schema::described_string("Absolute path to the audio file on the host.")),("source", schema::enumeration(&["file","speech","silence","host","off"])),("text", schema::described_string("Up to 256 characters.")),("voice", schema::described_string("Name or identifier of an installed voice."))], &["source"]),
        annotations: support::mutating_annotations("Set microphone", false, false),
        output_schema: Some(schema::root_object(&[("applicationId", schema::string()),("audioDuration", schema::number()),("defaultInput", schema::string()),("deviceId", schema::string()),("history", history_schema()),("injecting", schema::boolean()),("input", schema::string()),("inputs", inputs_schema()),("level", schema::number_range(Some(0.0), Some(1.0))),("pending", schema::boolean()),("permission", schema::string()),("source", schema::string()),("supportedSources", schema::array(schema::string())),("unsupportedReason", schema::string())], &["deviceId","supportedSources","source","injecting","pending","permission","history","inputs"])),
        meta: None,
    }
}

pub(crate) fn list_microphone_presets() -> Tool {
    Tool {
        name: "list_microphone_presets".into(),
        title: "List microphone presets".into(),
        description: "Lists an app's file and speech presets: pinned ones and the five it heard most recently (pinned false). Check get_microphone for support before using a preset.".into(),
        input_schema: schema::root_object(&[("applicationId", schema::string())], &["applicationId"]),
        annotations: support::read_only_annotations("List microphone presets"),
        output_schema: Some(schema::root_object(&[("applicationId", schema::string()),("presets", presets_schema())], &["applicationId","presets"])),
        meta: None,
    }
}

pub(crate) fn save_microphone_preset() -> Tool {
    Tool {
        name: "save_microphone_preset".into(),
        title: "Save microphone preset".into(),
        description: "Saves a file or speech source for an app without activating it, pinned unless pinned is false. Pass presetId to rename, change or pin an existing one.".into(),
        input_schema: schema::root_object(&[("applicationId", schema::string()),("language", schema::described_string("Speech language code, such as en-US.")),("loop", schema::boolean()),("name", schema::string()),("path", schema::described_string("Absolute path to the audio file on the host.")),("pinned", schema::boolean()),("presetId", schema::string()),("source", schema::enumeration(&["file","speech"])),("text", schema::described_string("Up to 256 characters.")),("voice", schema::described_string("Name or identifier of an installed voice."))], &["applicationId","name","source"]),
        annotations: support::mutating_annotations("Save microphone preset", false, false),
        output_schema: Some(schema::root_object(&[("applicationId", schema::string()),("presets", presets_schema())], &["applicationId","presets"])),
        meta: None,
    }
}

pub(crate) fn delete_microphone_preset() -> Tool {
    Tool {
        name: "delete_microphone_preset".into(),
        title: "Delete microphone preset".into(),
        description: "Deletes an app's saved microphone preset. Find its ID with list_microphone_presets.".into(),
        input_schema: schema::root_object(
            &[("applicationId", schema::string()), ("presetId", schema::string())],
            &["applicationId", "presetId"],
        ),
        annotations: support::mutating_annotations("Delete microphone preset", true, true),
        output_schema: Some(schema::root_object(
            &[("applicationId", schema::string()), ("presets", presets_schema())],
            &["applicationId", "presets"],
        )),
        meta: None,
    }
}

fn inputs_schema() -> Value {
    schema::array(schema::object(&[("id", schema::string()), ("name", schema::string())], &["id", "name"]))
}

fn history_schema() -> Value {
    schema::array(schema::object(
        &[
            ("duration", schema::number()),
            ("fileName", schema::string()),
            ("kind", schema::string()),
            ("source", schema::string()),
            ("text", schema::string()),
            ("timestamp", schema::number()),
        ],
        &["source", "kind", "timestamp"],
    ))
}

fn presets_schema() -> Value {
    schema::array(schema::object(
        &[
            ("id", schema::string()),
            ("name", schema::string()),
            ("pinned", schema::boolean()),
            (
                "selection",
                schema::object(
                    &[
                        ("applicationId", schema::string()),
                        ("language", schema::described_string("Speech language code, such as en-US.")),
                        ("loop", schema::boolean()),
                        ("path", schema::described_string("Absolute path to the audio file on the host.")),
                        ("source", schema::enumeration(&["file", "speech"])),
                        ("text", schema::described_string("Up to 256 characters.")),
                        ("voice", schema::described_string("Name or identifier of an installed voice.")),
                    ],
                    &["source", "applicationId"],
                ),
            ),
            ("usedAt", schema::number()),
        ],
        &["id", "name", "selection", "pinned"],
    ))
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("get_microphone", read);
    handlers.tool("set_microphone", set);
    handlers.tool("list_microphone_presets", list_presets);
    handlers.tool("save_microphone_preset", save_preset);
    handlers.tool("delete_microphone_preset", delete_preset);
}

const SOURCES: &[&str] = &["file", "speech", "silence", "host", "off"];

fn selected_device(context: &ToolContext, arguments: &ToolArguments) -> Result<String, ToolFailure> {
    match arguments.get("deviceId") {
        None => context.device(None),
        Some(Value::String(device)) => context.device(Some(device)),
        Some(_) => refuse("deviceId must be a string."),
    }
}

async fn read(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    reject_unknown_keys(&arguments, &["deviceId"], None)?;
    let device = selected_device(&context, &arguments)?;
    told(&context.client.microphone(&device).await?)
}

async fn set(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let device = selected_device(&context, &arguments)?;
    let selection: MicrophoneSelection = decode(
        arguments,
        &["deviceId", "source", "applicationId", "path", "loop", "text", "voice", "language", "input"],
    )?;
    if !SOURCES.contains(&selection.source.as_str()) {
        return refuse(format!("source must be one of {}.", SOURCES.join(", ")));
    }
    told(&context.client.set_microphone(&selection, &device).await?)
}

/// The state, with the input the host source plays in place of the whole selection.
fn told(state: &MicrophoneState) -> ToolAnswer {
    let mut output = structured(state)?;
    if let Some(fields) = output.as_object_mut() {
        fields.remove("selection");
        if let Some(input) = state.selection.as_ref().and_then(|selection| selection.input.as_ref()) {
            fields.insert("input".to_owned(), json!(input));
        }
    }
    answer(&format!("Microphone on {}: {}.", state.device_id, state.source), &output)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ListArguments {
    application_id: String,
}

async fn list_presets(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: ListArguments = decode(arguments, &["applicationId"])?;
    let result = context.client.microphone_presets(&arguments.application_id).await?;
    answer(&format!("{} microphone presets.", result.presets.len()), &result)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SaveArguments {
    application_id: String,
    name: String,
    preset_id: Option<String>,
    pinned: Option<bool>,
}

async fn save_preset(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    const KEYS: &[&str] =
        &["source", "applicationId", "path", "loop", "text", "voice", "language", "name", "presetId", "pinned"];
    let fields: SaveArguments = decode(arguments.clone(), KEYS)?;
    let selection: MicrophoneSelection = decode(arguments, KEYS)?;
    let preset = MicrophonePreset {
        id: fields.preset_id.unwrap_or_default(),
        name: fields.name,
        selection,
        pinned: fields.pinned.unwrap_or(true),
        used_at: None,
    };
    let result = context.client.save_microphone_preset(&preset).await?;
    answer(&format!("Saved microphone preset for {}.", fields.application_id), &result)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DeleteArguments {
    application_id: String,
    preset_id: String,
}

async fn delete_preset(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: DeleteArguments = decode(arguments, &["applicationId", "presetId"])?;
    let result = context.client.delete_microphone_preset(&arguments.preset_id, &arguments.application_id).await?;
    answer(&format!("Deleted microphone preset {}.", arguments.preset_id), &result)
}
