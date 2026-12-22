//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::values::*;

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
