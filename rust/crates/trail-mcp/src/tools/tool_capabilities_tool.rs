//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer, structured};
use crate::toolsets::{self, TrailMcpSessionToolsets};
use crate::values::*;
use serde_json::json;
use trail_logging::{Area, LogValue, Logger};

pub(crate) fn list_capabilities() -> Tool {
    Tool {
        name: "list_capabilities".into(),
        title: "List Capabilities".into(),
        description: "Reports the finite TrailTools operations available for a selected device, and which toolsets (groups of tools) are on or off, with how to turn one on (set_toolsets).".into(),
        input_schema: schema::root_object(&[("deviceId", support::device_id_schema())], &[]),
        annotations: support::read_only_annotations("List Capabilities"),
        output_schema: Some(schema::root_object(&[("capabilities", schema::array(schema::object(&[("capabilityId", schema::enumeration(&values::<ToolCapabilityID>())),("diagnostic", common::safe_diagnostic()),("operations", schema::array(schema::object(&[("diagnostic", common::safe_diagnostic()),("operationId", schema::string()),("status", schema::enumeration(&["ready","degraded","unavailable"]))], &["operationId","status"]))),("status", schema::enumeration(&["ready","degraded","unavailable"]))], &["capabilityId","status","operations"]))),("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("howToEnable", schema::string()),("metadata", common::response_metadata()),("providerId", schema::string()),("sessionId", schema::string()),("toolsets", schema::array(schema::object(&[("enabled", schema::boolean()),("id", schema::enumeration(&values::<TrailToolset>())),("summary", schema::string())], &["id","enabled","summary"])))], &["providerId","deviceId","sessionId","generation","capabilities","metadata"])),
        meta: None,
    }
}

static LOG: Logger = Logger::new(Area::Mcp, "capabilities");

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("list_capabilities", run);
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let device = context.only_device(arguments)?;
    let report = context.client.tool_capabilities(&device).await?;
    let session = match super::toolsets_tool::session_toolsets(&context).await {
        Ok(session) => Some(session),
        Err(error) => {
            LOG.debug(
                "list_capabilities could not read the toolsets; reporting without them",
                &[("error", LogValue::error(&error))],
            );
            None
        }
    };
    let off = session.as_ref().map(|session| format!("; toolsets off: {}", off_list(session))).unwrap_or_default();
    let mut output = structured(&report)?;
    if let (Some(session), Some(fields)) = (&session, output.as_object_mut()) {
        let sets: Vec<_> = TrailToolset::ALL
            .iter()
            .map(|toolset| {
                json!({
                    "id": toolset.as_str(),
                    "enabled": session.enabled.contains(toolset),
                    "summary": toolset.summary(),
                })
            })
            .collect();
        fields.insert("toolsets".to_owned(), sets.into());
        let how = if session.pinned { toolsets::PINNED_NOTE } else { toolsets::HOW_TO_ENABLE };
        fields.insert("howToEnable".to_owned(), how.into());
    }
    let count = report.capabilities.len();
    answer(&format!("Trail reported {count} tool capabilities for {}{off}.", report.device_id), &output)
}

fn off_list(session: &TrailMcpSessionToolsets) -> String {
    let off: Vec<&str> = TrailToolset::ALL
        .iter()
        .filter(|toolset| !session.enabled.contains(toolset))
        .map(|toolset| toolset.as_str())
        .collect();
    if off.is_empty() { "none".to_owned() } else { off.join(", ") }
}
