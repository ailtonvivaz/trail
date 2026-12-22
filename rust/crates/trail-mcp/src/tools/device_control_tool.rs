//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer};
use serde_json::Value;
use trail_api as api;

pub(crate) fn get_device_control() -> Tool {
    Tool {
        name: "get_device_control".into(),
        title: "Get device control".into(),
        description: "Reads which agent (CLI or MCP client) currently holds exclusive control of the device, or reports it free. Never opens a Session. To clear an active reservation use release_device_control.".into(),
        input_schema: schema::root_object(&[("deviceId", support::device_id_schema())], &[]),
        annotations: support::read_only_annotations("Get device control"),
        output_schema: Some(schema::root_object(&[("controller", controller_schema()),("deviceId", schema::string()),("metadata", common::response_metadata())], &["deviceId","metadata"])),
        meta: None,
    }
}

pub(crate) fn release_device_control() -> Tool {
    Tool {
        name: "release_device_control".into(),
        title: "Release device control".into(),
        description: "Clears the active agent's exclusive control reservation on the device immediately without locking it or ending its Session. Needs the user's yes: pass confirm: true only after they agreed.".into(),
        input_schema: schema::root_object(&[("deviceId", support::device_id_schema())], &[]),
        annotations: support::mutating_annotations("Release device control", true, true),
        output_schema: Some(schema::root_object(&[("deviceId", schema::string()),("metadata", common::response_metadata()),("previousController", controller_schema()),("released", schema::boolean())], &["deviceId","released","metadata"])),
        meta: None,
    }
}

fn controller_schema() -> Value {
    schema::object(
        &[
            ("active", schema::boolean()),
            (
                "client",
                schema::object(
                    &[("instanceId", schema::string()), ("kind", schema::string()), ("name", schema::string())],
                    &["kind", "instanceId"],
                ),
            ),
            ("sinceMonotonicNanoseconds", schema::integer_range(Some(0), None)),
        ],
        &["client", "active", "sinceMonotonicNanoseconds"],
    )
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("get_device_control", read);
    handlers.tool("release_device_control", release);
}

async fn read(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let device = context.only_device(arguments)?;
    let state = context.client.device_control(&device).await?;
    let text = match &state.controller {
        Some(controller) => format!("{} is controlled by {}.", state.device_id, label(controller)),
        None => format!("{} is free.", state.device_id),
    };
    answer(&text, &state)
}

async fn release(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let device = context.only_device(arguments)?;
    let receipt = context.client.release_device_control(&device).await?;
    let text = match &receipt.previous_controller {
        Some(previous) if receipt.released => {
            format!("Released control of {} from {}.", receipt.device_id, label(previous))
        }
        _ => format!("{} was already free.", receipt.device_id),
    };
    answer(&text, &receipt)
}

fn label(driver: &api::DeviceDriver) -> String {
    let client = &driver.client;
    match &client.name {
        Some(name) => name.to_string(),
        None => format!("{} ({})", client.kind.as_str(), client.instance_id),
    }
}
