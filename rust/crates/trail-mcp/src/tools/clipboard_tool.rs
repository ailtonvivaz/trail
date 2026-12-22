//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, ToolSplit, answer, operation, refuse};
use serde::Deserialize;
use serde_json::json;

pub(crate) fn get_clipboard() -> Tool {
    Tool {
        name: "get_clipboard".into(),
        title: "Get clipboard".into(),
        description: "Reads the text clipboard of a device. Write it with set_clipboard.".into(),
        input_schema: schema::as_root(
            json!({"additionalProperties": false,"properties": json!({"deviceId": support::device_id_schema(),"operation": schema::constant_string("read")}),"required": [],"type": "object"}),
        ),
        annotations: support::read_only_annotations("Get clipboard"),
        output_schema: Some(schema::root_object(
            &[
                ("deviceID", schema::string()),
                ("generation", schema::integer_range(Some(0), None)),
                ("metadata", common::response_metadata()),
                ("sessionID", schema::string()),
                ("text", schema::bounded_string(262144)),
            ],
            &["deviceID", "sessionID", "generation", "metadata", "text"],
        )),
        meta: None,
    }
}

pub(crate) fn set_clipboard() -> Tool {
    Tool {
        name: "set_clipboard".into(),
        title: "Set clipboard".into(),
        description: "Writes text to the clipboard of a Trail device, replacing what it held.".into(),
        input_schema: schema::root_object(
            &[
                ("deviceId", support::device_id_schema()),
                ("operation", schema::constant_string("write")),
                ("text", schema::bounded_string(262144)),
            ],
            &["text"],
        ),
        annotations: support::mutating_annotations("Set clipboard", true, true),
        output_schema: Some(schema::root_object(
            &[
                ("byteCount", schema::integer_range(Some(0), None)),
                ("deviceID", schema::string()),
                ("generation", schema::integer_range(Some(0), None)),
                ("metadata", common::response_metadata()),
                ("sessionID", schema::string()),
            ],
            &["deviceID", "sessionID", "generation", "metadata", "byteCount"],
        )),
        meta: None,
    }
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.split("get_clipboard", ToolSplit::of(&["read"]), run);
    handlers.split("set_clipboard", ToolSplit::of(&["write"]), run);
}

#[derive(Clone, Copy)]
enum Operation {
    Read,
    Write,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    device_id: Option<String>,
    text: Option<String>,
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let (operation, keys) = operation(
        &arguments,
        &[("read", Operation::Read, &["deviceId"]), ("write", Operation::Write, &["deviceId", "text"])],
        "Clipboard operation must be read or write.",
    )?;
    let arguments: Arguments = decode(arguments, &keys)?;
    let device = context.device(arguments.device_id.as_deref())?;
    match operation {
        Operation::Read => {
            let output = context.client.read_clipboard(&device).await?;
            answer(&format!("Read clipboard text from {}.", output.device_id), &output)
        }
        Operation::Write => {
            let Some(text) = &arguments.text else {
                return refuse("Clipboard write requires text.");
            };
            let output = context.client.write_clipboard(&device, text).await?;
            answer(&format!("Wrote {} UTF-8 bytes to {}.", output.byte_count, output.device_id), &output)
        }
    }
}
