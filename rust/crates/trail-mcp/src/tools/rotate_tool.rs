//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer};
use serde::Deserialize;
use serde_json::json;
use trail_api as api;

pub(crate) fn rotate_device() -> Tool {
    Tool {
        name: "rotate_device".into(),
        title: "Rotate Device".into(),
        description: "Holds the device in a physical orientation: portrait, portraitUpsideDown, landscapeLeft (top turned left) or landscapeRight. One contract for every device, foldable or not, headless as Device Hub's orientation picker. Returns once the device took the turn; the guest redraws for it and an app that keeps one orientation stays as it is. The screen geometry reports the turn a moment later, so snapshots and refs taken before it are stale.".into(),
        input_schema: schema::root_object(&[("deviceId", support::device_id_schema()),("orientation", schema::enumeration(&["portrait","portraitUpsideDown","landscapeLeft","landscapeRight"]))], &["orientation"]),
        annotations: support::mutating_annotations("Rotate Device", false, true),
        output_schema: Some(schema::root_object(&[("deviceId", schema::string()),("durationMilliseconds", schema::integer_range(Some(0), None)),("generation", schema::integer_range(Some(1), None)),("metadata", common::response_metadata()),("orientation", schema::enumeration(&["portrait","portraitUpsideDown","landscapeLeft","landscapeRight"])),("sequence", schema::integer_range(Some(1), None)),("sessionId", schema::string())], &["deviceId","sessionId","generation","sequence","orientation","durationMilliseconds","metadata"])),
        meta: None,
    }
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("rotate_device", run);
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    device_id: Option<String>,
    orientation: api::DevicePhysicalOrientation,
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: Arguments = decode(arguments, &["deviceId", "orientation"])?;
    let device = context.device(arguments.device_id.as_deref())?;
    let result = context.client.change_device_orientation(&device, arguments.orientation).await?;
    answer(
        &format!("Held {}.", result.orientation.as_str()),
        &json!({
            "deviceId": result.device_id,
            "sessionId": result.session_id,
            "generation": result.generation,
            "sequence": result.sequence,
            "orientation": result.orientation,
            "durationMilliseconds": result.duration_milliseconds,
            "metadata": result.metadata,
        }),
    )
}
