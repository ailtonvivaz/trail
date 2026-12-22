//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, ToolSplit, answer, operation, refuse};
use serde::Deserialize;
use serde_json::Value;
use serde_json::json;
use trail_client_models::{DeviceRotationLockResult, DeviceRotationLockState};

pub(crate) fn get_rotation_lock() -> Tool {
    Tool {
        name: "get_rotation_lock".into(),
        title: "Read rotation lock".into(),
        description: "Reads a physical Android device's own auto-rotate setting: automatic (the sensor decides), changedByTrail (Trail locked it and gives the user's own setting back when the Session ends) and lockedTurns (0...3 quarter turns it is held at, absent while automatic). Change it with set_rotation_lock. Simulators, emulators and iPhones have none: capability_unavailable.".into(),
        input_schema: schema::as_root(json!({"additionalProperties": false,"properties": json!({"deviceId": support::device_id_schema(),"operation": schema::constant_string("status")}),"required": [],"type": "object"})),
        annotations: support::read_only_annotations("Read rotation lock"),
        output_schema: Some(schema::root_object(&[("deviceId", schema::string()),("generation", schema::integer_range(Some(1), None)),("metadata", common::response_metadata()),("sessionId", schema::string()),("state", state_schema())], &["deviceId","sessionId","generation","state","metadata"])),
        meta: None,
    }
}

pub(crate) fn set_rotation_lock() -> Tool {
    Tool {
        name: "set_rotation_lock".into(),
        title: "Rotation Lock".into(),
        description: "Turns a physical Android device's auto-rotate on (automatic true: the sensor decides again, and the restoration Trail owed the user is settled) or off (automatic false: holds the interface at the rotation it has now, after Trail saves the user's own setting; a device already locked is left as it is). rotate_device locks the rotation too, because the device would turn the interface back to its sensor within a moment. A rotation change is a geometry change: snapshots and refs taken before it are stale. Simulators, emulators and iPhones have none: capability_unavailable.".into(),
        input_schema: schema::root_object(&[("automatic", schema::described_boolean("true: the sensor decides the rotation. false: hold the interface at its current rotation.")),("deviceId", support::device_id_schema()),("operation", schema::constant_string("set"))], &["automatic"]),
        annotations: support::mutating_annotations("Rotation Lock", false, true),
        output_schema: Some(schema::root_object(&[("deviceId", schema::string()),("generation", schema::integer_range(Some(1), None)),("metadata", common::response_metadata()),("sessionId", schema::string()),("state", state_schema())], &["deviceId","sessionId","generation","state","metadata"])),
        meta: None,
    }
}

fn state_schema() -> Value {
    schema::object(
        &[
            ("automatic", schema::boolean()),
            ("changedByTrail", schema::boolean()),
            ("lockedTurns", schema::integer_range(Some(0), Some(3))),
        ],
        &["automatic", "changedByTrail"],
    )
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.split("get_rotation_lock", ToolSplit::of(&["status"]), run);
    handlers.split("set_rotation_lock", ToolSplit::of(&["set"]), run);
}

#[derive(Clone, Copy)]
enum Operation {
    Status,
    Set,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    device_id: Option<String>,
    automatic: Option<bool>,
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let (operation, keys) = operation(
        &arguments,
        &[("status", Operation::Status, &["deviceId"]), ("set", Operation::Set, &["deviceId", "automatic"])],
        "Rotation lock operation is invalid.",
    )?;
    let arguments: Arguments = decode(arguments, &keys)?;
    let device = context.device(arguments.device_id.as_deref())?;
    let result = match (operation, arguments.automatic) {
        (Operation::Status, _) => context.client.device_rotation_lock(&device).await?,
        (Operation::Set, Some(automatic)) => context.client.set_device_rotation_lock(&device, automatic).await?,
        (Operation::Set, None) => return refuse("Rotation lock set needs automatic."),
    };
    told(&result)
}

fn told(result: &DeviceRotationLockResult) -> ToolAnswer {
    answer(
        &summary(&result.state),
        &json!({
            "deviceId": result.device_id,
            "sessionId": result.session_id,
            "generation": result.generation,
            "state": result.state,
            "metadata": result.metadata,
        }),
    )
}

fn summary(state: &DeviceRotationLockState) -> String {
    if state.automatic {
        return "Auto-rotate is on.".to_owned();
    }
    let who = if state.changed_by_trail {
        "locked by Trail (restored when the Session ends)"
    } else {
        "locked on the device"
    };
    format!("Auto-rotate is off, held at {} quarter turns, {who}.", state.locked_turns.unwrap_or(0))
}
