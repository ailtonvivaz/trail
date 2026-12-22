//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::schema;
use crate::tool::Annotations;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer};
use serde_json::json;
use trail_logging::{Area, LogValue, Logger};

pub(crate) fn probe_stream() -> Tool {
    Tool {
        name: "probe_stream".into(),
        title: "Probe Stream".into(),
        description: "Open and immediately close a Trail screen stream to verify Runtime R5 availability.".into(),
        input_schema: schema::root_object(
            &[(
                "deviceId",
                schema::described_string(
                    "Device selector: canonical ID, short reference, exact name, or unique platform. Uses TRAIL_DEVICE or automatic selection when omitted.",
                ),
            )],
            &[],
        ),
        annotations: Annotations {
            title: None,
            read_only_hint: true,
            destructive_hint: false,
            idempotent_hint: true,
            open_world_hint: false,
        },
        output_schema: Some(schema::root_object(
            &[
                ("deviceId", schema::string()),
                ("generation", schema::integer_range(Some(0), None)),
                ("reconnected", schema::boolean()),
                ("sessionId", schema::string()),
                ("streamId", schema::string()),
            ],
            &["streamId", "deviceId", "sessionId", "generation", "reconnected"],
        )),
        meta: None,
    }
}

static LOG: Logger = Logger::new(Area::Mcp, "stream");

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("probe_stream", run);
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let device = context.only_device(arguments)?;
    let stream = context.client.open_screen_stream_probe(&device).await?;
    let opened = stream.opened();
    if let Err(error) = stream.close().await {
        LOG.debug(
            "Trail MCP screen stream close failed",
            &[
                ("tool", LogValue::public("probe_stream")),
                ("device", LogValue::id(&opened.device_id)),
                ("stream", LogValue::id(&opened.stream_id)),
                ("error.type", LogValue::error_type(&error)),
            ],
        );
        return Err(error.into());
    }
    answer(
        "Screen stream opened and closed.",
        &json!({
            "streamId": opened.stream_id,
            "deviceId": opened.device_id,
            "sessionId": opened.session_id,
            "generation": opened.generation,
            "reconnected": opened.reconnected,
        }),
    )
}
