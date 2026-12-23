//! `get_sound_output` and `set_sound_output`.

use crate::arguments::decode;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use trail_base::the_host;
use trail_client_models::{SoundOutputChange, SoundOutputState};

pub(crate) fn get_sound_output() -> Tool {
    Tool {
        name: "get_sound_output".into(),
        title: "Read sound output".into(),
        description: "Reads whether the person hears this simulator or emulator on the Mac. A device you use is silent there by default; videos still record its sound. played says it made a sound since you started using it.".into(),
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
        description: "Lets the person hear this device on the Mac (muted false) or silences it again, until you finish using it. Turn it on only when they ask. It never changes what the person chose: that fails with forbidden.".into(),
        input_schema: schema::root_object(
            &[("deviceId", support::device_id_schema()), ("muted", schema::boolean())],
            &["muted"],
        ),
        annotations: support::mutating_annotations("Set sound output", false, true),
        output_schema: Some(output_schema()),
        meta: None,
    }
}

fn output_schema() -> Value {
    schema::root_object(
        &[
            ("deviceId", schema::string()),
            ("heard", schema::boolean()),
            ("silence", schema::enumeration(&["person", "agent"])),
            ("played", schema::boolean()),
            ("needsDriver", schema::boolean()),
            ("unsupportedReason", schema::string()),
        ],
        &["deviceId", "heard", "played", "needsDriver"],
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
    muted: bool,
}

async fn read(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: ReadArguments = decode(arguments, &["deviceId"])?;
    let device = context.device(arguments.device_id.as_deref())?;
    told(&context.client.sound_output(&device).await?)
}

async fn set(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: ChangeArguments = decode(arguments, &["deviceId", "muted"])?;
    let device = context.device(arguments.device_id.as_deref())?;
    let change = SoundOutputChange::Muted(arguments.muted);
    told(&context.client.change_sound_output(&change, &device).await?)
}

/// What an agent can act on: the host's outputs are the person's to choose.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Output<'a> {
    device_id: &'a str,
    heard: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    silence: Option<&'a str>,
    played: bool,
    needs_driver: bool,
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
        unsupported_reason: state.unsupported_reason.as_deref(),
    };
    let text = match state.silence.as_deref() {
        Some("person") => "The person turned this device's sound off.",
        Some("agent") => concat!("Silent on ", the_host!(), " while an agent uses the device."),
        _ => concat!("The person hears this device on ", the_host!(), "."),
    };
    answer(text, &output)
}
