//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer, refuse};
use crate::values::*;
use serde::Deserialize;
use trail_api as api;
use trail_client_models::NetworkFlowQueryFilter;

pub(crate) fn list_network_flows() -> Tool {
    Tool {
        name: "list_network_flows".into(),
        title: "List Network flows".into(),
        description: "Lists recent flow summaries, reads one redacted flow, or reports body-schema availability from the daemon's finite traffic ring.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("deviceId", support::device_id_schema()),("host", schema::described_string("Only flows whose URL host contains this text (case-insensitive).")),("limit", schema::integer_range(Some(1), Some(100))),("method", schema::described_string("Only flows with this HTTP method (case-insensitive).")),("operation", schema::constant_string("list")),("route", schema::described_string("Only flows whose URL path contains this text (case-sensitive).")),("status", schema::described_string("Only flows with this status: a code (404) or a class (4xx). Flows without a response never match.")),("trafficId", schema::string())], &["operation","trafficId"]),schema::object(&[("deviceId", support::device_id_schema()),("flowId", schema::string()),("limit", schema::integer_range(Some(1), Some(100))),("operation", schema::constant_string("detail")),("trafficId", schema::string())], &["operation","trafficId","flowId"]),schema::object(&[("deviceId", support::device_id_schema()),("flowId", schema::string()),("limit", schema::integer_range(Some(1), Some(100))),("operation", schema::constant_string("schema")),("trafficId", schema::string())], &["operation","trafficId","flowId"])]),
        annotations: support::read_only_annotations("List Network flows"),
        output_schema: Some(schema::root_object(&[("active", schema::boolean()),("deviceId", schema::string()),("droppedEventCount", schema::integer_range(Some(0), None)),("events", schema::bounded_array(schema::object(&[("body", schema::object(&[("byteCount", schema::integer_range(Some(0), None)),("capturedByteCount", schema::integer_range(Some(0), None)),("contentType", schema::string()),("reference", schema::object(&[("byteCount", schema::integer_range(Some(0), None)),("capturedCount", schema::integer_range(Some(0), None)),("charset", schema::string()),("contentEncoding", schema::string()),("filename", schema::string()),("mediaType", schema::string()),("sha256", schema::string()),("truncated", schema::boolean())], &["sha256","byteCount","capturedCount","truncated"])),("truncated", schema::boolean())], &["byteCount","capturedByteCount","truncated"])),("errorCode", schema::string()),("errorMessage", schema::string()),("failureKind", schema::enumeration(&values::<NetworkFailureKind>())),("failureStage", schema::enumeration(&values::<NetworkFailureStage>())),("kind", schema::enumeration(&values::<NetworkEventKind>())),("method", schema::string()),("monotonicNanoseconds", schema::integer_range(Some(0), None)),("observedAt", schema::string()),("status", schema::integer_range(Some(100), Some(599))),("statusText", schema::string()),("timing", schema::object(&[("phases", schema::bounded_array(schema::object(&[("durationMilliseconds", schema::number_range(Some(0.0), None)),("kind", schema::enumeration(&["upload","wait","download"])),("startMilliseconds", schema::number_range(Some(0.0), None))], &["kind","startMilliseconds","durationMilliseconds"]), 8)),("totalMilliseconds", schema::number_range(Some(0.0), None))], &["phases"])),("url", schema::string())], &["kind","observedAt"]), 4)),("flows", schema::bounded_array(schema::object(&[("eventKinds", schema::bounded_array(schema::enumeration(&values::<NetworkEventKind>()), 4)),("flowId", schema::string()),("method", schema::string()),("observedAt", schema::string()),("status", schema::integer_range(Some(100), Some(599))),("url", schema::string())], &["flowId","observedAt","eventKinds"]), 100)),("metadata", common::response_metadata()),("operation", schema::enumeration(&values::<NetworkFlowQueryOperation>())),("schemas", schema::bounded_array(schema::object(&[("contentType", schema::string()),("direction", schema::enumeration(&values::<NetworkBodyDirection>())),("reason", schema::constant_string("body_not_retained")),("schemaAvailable", schema::boolean())], &["direction","schemaAvailable","reason"]), 2)),("trafficId", schema::string())], &["deviceId","trafficId","operation","active","droppedEventCount","flows","events","schemas","metadata"])),
        meta: None,
    }
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("list_network_flows", run);
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    operation: api::NetworkFlowQueryOperation,
    device_id: Option<String>,
    traffic_id: String,
    flow_id: Option<String>,
    limit: Option<i64>,
    host: Option<String>,
    method: Option<String>,
    status: Option<String>,
    route: Option<String>,
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: Arguments = decode(
        arguments,
        &["operation", "deviceId", "trafficId", "flowId", "limit", "host", "method", "status", "route"],
    )?;
    let list = arguments.operation == api::NetworkFlowQueryOperation::List;
    if list != arguments.flow_id.is_none() {
        return refuse("Network flowId is required for detail/schema and forbidden for list.");
    }
    let limit = arguments.limit.unwrap_or(20);
    if !(1..=100).contains(&limit) {
        return refuse("Network flow limit must be between 1 and 100.");
    }
    let filter = NetworkFlowQueryFilter {
        host: arguments.host,
        method: arguments.method,
        status: arguments.status,
        route: arguments.route,
    };
    if !list && !filter.is_empty() {
        return refuse("Network host, method, status and route filters apply only to list.");
    }
    if let Err(error) = filter.validate() {
        return refuse(error.message);
    }
    let device = context.device_filter(arguments.device_id.as_deref())?;
    let result = context
        .client
        .query_network_flows(
            device.as_deref(),
            &arguments.traffic_id,
            arguments.operation,
            arguments.flow_id.as_deref(),
            limit,
            filter,
        )
        .await?;
    answer(&format!("Read {} retained Network flow(s).", result.flows.len()), &result)
}
