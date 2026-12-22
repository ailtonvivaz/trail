//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer};
use serde::Deserialize;

pub(crate) fn delete_device() -> Tool {
    Tool {
        name: "delete_device".into(),
        title: "Delete a device".into(),
        description: "Turns a simulator or emulator off if it is on, then deletes it with its apps and data. Irreversible. Refused for a physical device (invalid_argument), while another Trail holds it (device_in_use) and while an agent or command works on it (device_in_use_by_this_trail). Needs the user's yes.".into(),
        input_schema: schema::root_object(&[("deviceId", support::device_id_schema())], &["deviceId"]),
        annotations: support::mutating_annotations("Delete a device", true, false),
        output_schema: Some(schema::root_object(&[("deviceID", schema::string()),("metadata", common::response_metadata())], &["deviceID","metadata"])),
        meta: None,
    }
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("delete_device", run);
}

#[derive(Deserialize)]
struct Arguments {
    #[serde(rename = "deviceId")]
    device_id: String,
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: Arguments = decode(arguments, &["deviceId"])?;
    let receipt = context.client.delete_device(&arguments.device_id).await?;
    answer(&format!("Deleted {}.", receipt.device_id), &receipt)
}
