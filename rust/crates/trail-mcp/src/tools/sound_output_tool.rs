//! `get_sound_output` and `set_sound_output`.

use crate::arguments::decode;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer, refuse};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use trail_base::the_host;
use trail_client_models::{SoundOutput, SoundOutputChange, SoundOutputState};

pub(crate) fn get_sound_output() -> Tool {
    Tool {
        name: "get_sound_output".into(),
        title: "Read sound output".into(),
        description: "Reads whether this simulator or emulator is heard on the Mac, where it plays (output) and the Mac's outputs. A device you use is silent there by default (muteForAgents); videos still record its sound. played says it made a sound since you started using it.".into(),
        input_schema: schema::root_object(&[("deviceId", support::device_id_schema())], &[]),
        annotations: support::read_only_annotations("Read sound output"),
        output_schema: Some(output_schema()),
        meta: None,
    }
}

pub(crate) fn set_sound_output() -> Tool {
    Tool {
        name: "set_sound_output".into(),
        title: "Set sound output".into(),
        description: "Changes one thing. muted false makes this device heard on the Mac and true silences it. Act on the device first: then it ends when you finish. Before your first action it stays with the device, and a device that agents mute goes silent again as you start. output stays with the device: system (the Mac's current output), none (no sound) or an id from get_sound_output. muteForAgents false lets it be heard whenever an agent uses it.".into(),
        input_schema: schema::root_object(
            &[
                ("deviceId", support::device_id_schema()),
                ("muted", schema::boolean()),
                ("output", schema::string()),
                ("muteForAgents", schema::boolean()),
            ],
            &[],
        ),
        annotations: support::mutating_annotations("Set sound output", false, true),
        output_schema: Some(output_schema()),
        meta: None,
    }
}

fn output_schema() -> Value {
    let output = schema::object(&[("id", schema::string()), ("name", schema::string())], &["id", "name"]);
    schema::root_object(
        &[
            ("deviceId", schema::string()),
            ("heard", schema::boolean()),
            ("silence", schema::enumeration(&["person", "agent"])),
            ("played", schema::boolean()),
            ("needsDriver", schema::boolean()),
            ("output", schema::string()),
            ("outputAvailable", schema::boolean()),
            ("muteForAgents", schema::boolean()),
            ("outputs", schema::array(output)),
            ("defaultOutput", schema::string()),
            ("unsupportedReason", schema::string()),
        ],
        &["deviceId", "heard", "played", "needsDriver", "output", "outputAvailable", "muteForAgents", "outputs"],
    )
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("get_sound_output", read);
    handlers.tool("set_sound_output", set);
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ReadArguments {
    device_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ChangeArguments {
    device_id: Option<String>,
    muted: Option<bool>,
    output: Option<String>,
    mute_for_agents: Option<bool>,
}

async fn read(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: ReadArguments = decode(arguments, &["deviceId"])?;
    let device = context.device(arguments.device_id.as_deref())?;
    told(&context.client.sound_output(&device).await?)
}

async fn set(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: ChangeArguments = decode(arguments, &["deviceId", "muted", "output", "muteForAgents"])?;
    let device = context.device(arguments.device_id.as_deref())?;
    let change = match (arguments.muted, arguments.output, arguments.mute_for_agents) {
        (Some(muted), None, None) => SoundOutputChange::Muted(muted),
        (None, Some(output), None) => SoundOutputChange::Output(output),
        (None, None, Some(mute)) => SoundOutputChange::MuteForAgents(mute),
        _ => return refuse("Give exactly one of muted, output and muteForAgents."),
    };
    told(&context.client.change_sound_output(&change, &device).await?)
}

/// The state without what only a screen shows.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Output<'a> {
    device_id: &'a str,
    heard: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    silence: Option<&'a str>,
    played: bool,
    needs_driver: bool,
    output: &'a str,
    output_available: bool,
    mute_for_agents: bool,
    outputs: &'a [SoundOutput],
    #[serde(skip_serializing_if = "Option::is_none")]
    default_output: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    unsupported_reason: Option<&'a str>,
}

fn told(state: &SoundOutputState) -> ToolAnswer {
    let output = Output {
        device_id: &state.device_id,
        heard: state.silence.is_none(),
        silence: state.silence.as_deref(),
        played: state.played,
        needs_driver: state.needs_driver,
        output: &state.output,
        output_available: state.output_available,
        mute_for_agents: state.mute_for_agents,
        outputs: &state.outputs,
        default_output: state.default_output.as_deref(),
        unsupported_reason: state.unsupported_reason.as_deref(),
    };
    let text = match state.silence.as_deref() {
        Some("person") => "This device's sound is turned off.",
        Some("agent") => concat!("Silent on ", the_host!(), " while an agent uses the device."),
        _ => concat!("This device is heard on ", the_host!(), "."),
    };
    answer(text, &output)
}
