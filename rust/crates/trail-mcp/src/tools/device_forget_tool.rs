//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer};
use serde::Deserialize;

pub(crate) fn forget_device() -> Tool {
    Tool {
        name: "forget_device".into(),
        title: "Forget a device".into(),
        description: "Forgets a disconnected physical device so Trail stops listing it. Until then list_devices shows it as disconnected; plugged in or paired again, it is listed again. Refused for a simulator or emulator or a connected device (invalid_argument) and while this Trail uses the device (device_in_use_by_this_trail). Needs the user's yes.".into(),
        input_schema: schema::root_object(&[("deviceId", support::device_id_schema())], &["deviceId"]),
        annotations: support::mutating_annotations("Forget a device", true, true),
        output_schema: Some(schema::root_object(&[("deviceID", schema::string()),("metadata", common::response_metadata())], &["deviceID","metadata"])),
        meta: None,
    }
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("forget_device", run);
}

#[derive(Deserialize)]
struct Arguments {
    #[serde(rename = "deviceId")]
    device_id: String,
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: Arguments = decode(arguments, &["deviceId"])?;
    let receipt = context.client.forget_device(&arguments.device_id).await?;
    answer(&format!("Forgot {}.", receipt.device_id), &receipt)
}
