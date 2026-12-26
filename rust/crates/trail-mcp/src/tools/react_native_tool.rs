//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, ToolSplit, answer};
use crate::values::*;
use serde::Deserialize;
use serde_json::Value;

pub(crate) fn get_react_native() -> Tool {
    Tool {
        name: "get_react_native".into(),
        title: "Get React Native status".into(),
        description: "Whether the app is a React Native app in Debug whose JavaScript Trail can read through a reachable Metro (state `connected`), and why not otherwise (`noMetro`, `targetNotFound`, `ambiguousTarget`; `displaced` when another debugger, e.g. React Native DevTools, took an app that allows one debugger at a time). HTTP only. After `displaced`, connect_react_native lets Trail read the app again.".into(),
        input_schema: schema::root_object(&[("applicationId", schema::string()),("deviceId", support::device_id_schema()),("operation", schema::constant_string("status"))], &["applicationId"]),
        annotations: support::read_only_annotations("Get React Native status"),
        output_schema: Some(schema::root_object(&[("applicationId", schema::string()),("deviceId", schema::string()),("metadata", common::response_metadata()),("metro", schema::string()),("state", schema::enumeration(&values::<ReactNativeInspectionState>())),("target", target_schema())], &["deviceId","applicationId","state","metadata"])),
        meta: None,
    }
}

pub(crate) fn connect_react_native() -> Tool {
    Tool {
        name: "connect_react_native".into(),
        title: "Connect React Native".into(),
        description: "After get_react_native reports `displaced`, lets Trail read the app again: the next read takes the app back and React Native drops the other debugger (e.g. React Native DevTools), so only do it when the user asks.".into(),
        input_schema: schema::root_object(&[("applicationId", schema::string()),("deviceId", support::device_id_schema()),("operation", schema::constant_string("connect"))], &["applicationId"]),
        annotations: support::mutating_annotations("Connect React Native", false, true),
        output_schema: Some(schema::root_object(&[("applicationId", schema::string()),("deviceId", schema::string()),("metadata", common::response_metadata()),("metro", schema::string()),("state", schema::enumeration(&values::<ReactNativeInspectionState>())),("target", target_schema())], &["deviceId","applicationId","state","metadata"])),
        meta: None,
    }
}

fn target_schema() -> Value {
    schema::object(
        &[
            (
                "capabilities",
                schema::object(
                    &[("nativePageReloads", schema::boolean()), ("supportsMultipleDebuggers", schema::boolean())],
                    &["supportsMultipleDebuggers", "nativePageReloads"],
                ),
            ),
            ("deviceName", schema::string()),
            ("id", schema::string()),
            ("reactNativeVersion", schema::string()),
        ],
        &["id", "capabilities"],
    )
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.split("get_react_native", ToolSplit::of(&["status"]), run);
    handlers.split("connect_react_native", ToolSplit::of(&["connect"]), run);
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
enum Operation {
    Status,
    Connect,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    operation: Operation,
    device_id: Option<String>,
    application_id: String,
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: Arguments = decode(arguments, &["operation", "deviceId", "applicationId"])?;
    let device = context.device(arguments.device_id.as_deref())?;
    let status = match arguments.operation {
        Operation::Status => context.client.react_native_status(&device, &arguments.application_id).await?,
        Operation::Connect => context.client.reconnect_react_native(&device, &arguments.application_id).await?,
    };
    answer(&format!("React Native status: {}.", status.state.as_str()), &status)
}
