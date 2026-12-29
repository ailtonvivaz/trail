//! The saved devices of Appium servers. Servers and their keys are saved on the command line only,
//! so a key never goes through an agent.

use crate::arguments::decode;
use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer};
use serde::Deserialize;
use serde_json::Value;
use trail_api as api;
use trail_client_models::appium_devices_summary;

/// Extra capabilities are the server's own vocabulary, so this object stays open.
fn capabilities(description: &str) -> Value {
    serde_json::json!({ "type": "object", "description": description })
}

fn device() -> Value {
    let session = schema::object(
        &[("openForSeconds", schema::integer()), ("closesInSeconds", schema::integer())],
        &["openForSeconds"],
    );
    schema::object(
        &[
            ("deviceId", schema::string()),
            ("name", schema::string()),
            ("server", schema::string()),
            ("platform", schema::enumeration(&["ios", "android"])),
            ("environment", schema::enumeration(&["physical", "simulator", "emulator"])),
            ("model", schema::string()),
            ("osVersion", schema::string()),
            ("app", schema::string()),
            ("capabilities", capabilities("Extra capabilities.")),
            ("idleLimitSeconds", schema::integer()),
            ("session", session),
            ("endReason", schema::string()),
        ],
        &["deviceId", "name", "server", "platform", "environment", "idleLimitSeconds"],
    )
}

fn output() -> Value {
    schema::root_object(
        &[("devices", schema::array(device())), ("metadata", common::response_metadata())],
        &["devices", "metadata"],
    )
}

pub(crate) fn list_appium_devices() -> Tool {
    Tool {
        name: "list_appium_devices".into(),
        title: "List Appium devices".into(),
        description: "Lists the saved devices of Appium servers: server, settings, and for one that is on how long its session has been open and when it ends without use. Reading opens no session.".into(),
        input_schema: schema::root_object(&[], &[]),
        annotations: support::read_only_annotations("List Appium devices"),
        output_schema: Some(output()),
        meta: None,
    }
}

pub(crate) fn save_appium_device() -> Tool {
    Tool {
        name: "save_appium_device".into(),
        title: "Save an Appium device".into(),
        description: "Saves a device of a saved Appium server so it shows in list_devices. It opens no session; start_device does, and the server may charge for it until stop_device. A person saves servers and keys with `trail appium server add`.".into(),
        input_schema: schema::root_object(
            &[
                ("name", schema::described_string("A new name; select the device by it.")),
                ("server", schema::described_string("Name of a saved server.")),
                ("platform", schema::enumeration(&["ios", "android"])),
                ("environment", schema::enumeration(&["physical", "simulator", "emulator"])),
                ("model", schema::string()),
                ("osVersion", schema::string()),
                ("app", schema::described_string("App to install, as the server takes it.")),
                ("capabilities", capabilities("Extra capabilities, sent as they are. No keys or passwords.")),
                ("idleLimitSeconds", schema::integer_range(Some(30), Some(3600))),
            ],
            &["name", "server", "platform", "environment"],
        ),
        annotations: support::mutating_annotations("Save an Appium device", false, false),
        output_schema: Some(output()),
        meta: None,
    }
}

pub(crate) fn remove_appium_device() -> Tool {
    Tool {
        name: "remove_appium_device".into(),
        title: "Remove an Appium device".into(),
        description: "Removes a saved Appium device that is off. The device stays on its server.".into(),
        input_schema: schema::root_object(&[("deviceId", support::device_id_schema())], &["deviceId"]),
        annotations: support::mutating_annotations("Remove an Appium device", true, false),
        output_schema: Some(output()),
        meta: None,
    }
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("list_appium_devices", list);
    handlers.tool("save_appium_device", save);
    handlers.tool("remove_appium_device", remove);
}

async fn list(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    decode::<serde_json::Map<String, Value>>(arguments, &[])?;
    let devices = context.client.appium_devices().await?;
    answer(&appium_devices_summary(&devices), &devices)
}

async fn save(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let request: api::AddAppiumDeviceRequest = decode(
        arguments,
        &["name", "server", "platform", "environment", "model", "osVersion", "app", "capabilities", "idleLimitSeconds"],
    )?;
    let devices = context.client.add_appium_device(request).await?;
    answer(&appium_devices_summary(&devices), &devices)
}

#[derive(Deserialize)]
struct Remove {
    #[serde(rename = "deviceId")]
    device_id: String,
}

async fn remove(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: Remove = decode(arguments, &["deviceId"])?;
    let devices = context.client.remove_appium_device(&arguments.device_id).await?;
    answer(&appium_devices_summary(&devices), &devices)
}
