//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, ToolSplit, answer, operation, refuse};
use crate::values::*;
use serde::Deserialize;
use trail_api as api;

pub(crate) fn get_biometrics() -> Tool {
    Tool {
        name: "get_biometrics".into(),
        title: "Get biometrics".into(),
        description: "Reads the biometric state of a device: prompt (the biometric prompt on screen) or enrollment (whether a biometric is enrolled). Change it with set_biometric_enrollment or respond_biometric_prompt.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("prompt"))], &["operation"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("enrollment"))], &["operation"])]),
        annotations: support::read_only_annotations("Get biometrics"),
        output_schema: Some(schema::root_any_of(vec![schema::object(&[("active", schema::boolean()),("anchor", schema::object(&[("height", schema::number()),("width", schema::number()),("x", schema::number()),("y", schema::number())], &["x","y","width","height"])),("deviceID", schema::string()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("modality", schema::enumeration(&values::<BiometricModality>())),("purpose", schema::enumeration(&values::<BiometricPromptPurpose>())),("sessionID", schema::string())], &["deviceID","sessionID","generation","metadata","active","modality"]),schema::object(&[("deviceID", schema::string()),("enrolled", schema::boolean()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("sensor", schema::enumeration(&values::<BiometricModality>())),("sessionID", schema::string())], &["deviceID","sessionID","generation","metadata","enrolled"])])),
        meta: None,
    }
}

pub(crate) fn set_biometric_enrollment() -> Tool {
    Tool {
        name: "set_biometric_enrollment".into(),
        title: "Set biometric enrollment".into(),
        description: "Enrolls or removes the device's biometric (set_enrollment).".into(),
        input_schema: schema::root_object(
            &[
                ("deviceId", support::device_id_schema()),
                ("enrolled", schema::boolean()),
                ("operation", schema::constant_string("set_enrollment")),
            ],
            &["enrolled"],
        ),
        annotations: support::mutating_annotations("Set biometric enrollment", false, true),
        output_schema: Some(schema::root_object(
            &[
                ("deviceID", schema::string()),
                ("enrolled", schema::boolean()),
                ("generation", schema::integer_range(Some(0), None)),
                ("metadata", common::response_metadata()),
                ("sensor", schema::enumeration(&values::<BiometricModality>())),
                ("sessionID", schema::string()),
            ],
            &["deviceID", "sessionID", "generation", "metadata", "enrolled"],
        )),
        meta: None,
    }
}

pub(crate) fn respond_biometric_prompt() -> Tool {
    Tool {
        name: "respond_biometric_prompt".into(),
        title: "Respond to biometric prompt".into(),
        description: "Answers the biometric prompt on screen with a match or non-match (respond). A prompt with purpose enrollment is the device's Settings enrolling a fingerprint (the user enrolling by hand): match touches the sensor once per call, repeat until Settings finishes; non-match does not apply.".into(),
        input_schema: schema::root_object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("respond")),("outcome", schema::enumeration(&["match","non-match"]))], &["outcome"]),
        annotations: support::mutating_annotations("Respond to biometric prompt", false, false),
        output_schema: Some(schema::root_object(&[("deviceID", schema::string()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("outcome", schema::enumeration(&["match","non-match"])),("sessionID", schema::string())], &["deviceID","sessionID","generation","metadata","outcome"])),
        meta: None,
    }
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.split("get_biometrics", ToolSplit::of(&["prompt", "enrollment"]), run);
    handlers.split("set_biometric_enrollment", ToolSplit::of(&["set_enrollment"]), run);
    handlers.split("respond_biometric_prompt", ToolSplit::of(&["respond"]), run);
}

#[derive(Clone, Copy)]
enum Operation {
    Prompt,
    Enrollment,
    SetEnrollment,
    Respond,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    device_id: Option<String>,
    enrolled: Option<bool>,
    outcome: Option<api::BiometricMatchOutcome>,
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let (operation, keys) = operation(
        &arguments,
        &[
            ("prompt", Operation::Prompt, &["deviceId"]),
            ("enrollment", Operation::Enrollment, &["deviceId"]),
            ("set_enrollment", Operation::SetEnrollment, &["deviceId", "enrolled"]),
            ("respond", Operation::Respond, &["deviceId", "outcome"]),
        ],
        "Biometric operation must be prompt, enrollment, set_enrollment, or respond.",
    )?;
    let arguments: Arguments = decode(arguments, &keys)?;
    let device = context.device(arguments.device_id.as_deref())?;
    match operation {
        Operation::Prompt => {
            answer("Read biometric prompt state.", &context.client.detect_biometric_prompt(&device).await?)
        }
        Operation::Enrollment => {
            answer("Read biometric enrollment state.", &context.client.biometric_enrollment(&device).await?)
        }
        Operation::SetEnrollment => {
            let Some(enrolled) = arguments.enrolled else {
                return refuse("Biometric set_enrollment requires enrolled.");
            };
            let output = context.client.set_biometric_enrollment(&device, enrolled).await?;
            answer("Set biometric enrollment state.", &output)
        }
        Operation::Respond => {
            let Some(outcome) = arguments.outcome else {
                return refuse("Biometric respond requires outcome.");
            };
            let output = context.client.respond_to_biometric_prompt(&device, outcome).await?;
            answer("Responded to biometric prompt.", &output)
        }
    }
}
