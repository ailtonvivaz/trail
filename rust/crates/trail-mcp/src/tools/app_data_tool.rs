//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::{TrailMcpArgumentError, decode, reject_unknown_keys};
use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer, operation};
use crate::values::*;
use serde::Deserialize;

pub(crate) fn get_app_data() -> Tool {
    Tool {
        name: "get_app_data".into(),
        title: "Get app data".into(),
        description: "Lists the data sources of an application (sources) and reads one as bounded, read-only content or table rows (content, table).".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("applicationId", schema::string()),("deviceId", support::device_id_schema()),("operation", schema::constant_string("sources"))], &["operation","applicationId"]),schema::object(&[("applicationId", schema::string()),("deviceId", support::device_id_schema()),("operation", schema::constant_string("content")),("sourceId", schema::string())], &["operation","applicationId","sourceId"]),schema::object(&[("applicationId", schema::string()),("deviceId", support::device_id_schema()),("includeInternal", schema::boolean()),("limit", schema::integer_range(Some(1), Some(100))),("offset", schema::integer_range(Some(0), None)),("operation", schema::constant_string("table")),("sourceId", schema::string()),("table", schema::string())], &["operation","applicationId","sourceId","table"])]),
        annotations: support::read_only_annotations("Get app data"),
        output_schema: Some(schema::root_any_of(vec![schema::object(&[("applicationId", schema::string()),("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("note", schema::string()),("sessionId", schema::string()),("sources", schema::array(schema::object(&[("kind", schema::enumeration(&values::<AppDataSourceKind>())),("name", schema::string()),("sourceId", schema::string())], &["kind","name","sourceId"]))),("truncated", schema::boolean())], &["deviceId","sessionId","generation","applicationId","sources","truncated","metadata"]),schema::object(&[("applicationId", schema::string()),("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("groups", schema::array(schema::object(&[("entries", schema::array(schema::object(&[("key", schema::string()),("truncated", schema::boolean()),("type", schema::string()),("value", schema::string())], &["key","value","truncated"]))),("name", schema::string()),("truncated", schema::boolean())], &["name","entries","truncated"]))),("kind", schema::enumeration(&["keyValue","tables"])),("metadata", common::response_metadata()),("note", schema::string()),("sessionId", schema::string()),("sourceId", schema::string()),("tables", schema::array(schema::object(&[("internal", schema::boolean()),("name", schema::string()),("rowCount", schema::integer_range(Some(0), None)),("rowCountIsLowerBound", schema::boolean())], &["name","rowCount","internal"]))),("truncated", schema::boolean())], &["deviceId","sessionId","generation","applicationId","sourceId","kind","groups","tables","truncated","metadata"]),schema::object(&[("applicationId", schema::string()),("columns", schema::array(schema::string())),("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("note", schema::string()),("offset", schema::integer_range(Some(0), None)),("rows", schema::array(schema::array(schema::string()))),("sessionId", schema::string()),("sourceId", schema::string()),("table", schema::string()),("totalRows", schema::integer_range(Some(0), None)),("totalRowsIsLowerBound", schema::boolean()),("truncated", schema::boolean())], &["deviceId","sessionId","generation","applicationId","sourceId","table","columns","rows","totalRows","offset","truncated","metadata"])])),
        meta: None,
    }
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("get_app_data", run);
}

const DEFAULT_LIMIT: i64 = 50;
const KEYS: &[&str] =
    &["operation", "deviceId", "applicationId", "sourceId", "table", "offset", "limit", "includeInternal"];

#[derive(Clone, Copy)]
enum Operation {
    Sources,
    Content,
    Table,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    device_id: Option<String>,
    application_id: String,
    source_id: Option<String>,
    table: Option<String>,
    offset: Option<i64>,
    limit: Option<i64>,
    include_internal: Option<bool>,
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    reject_unknown_keys(&arguments, KEYS, None)?;
    let (operation, keys) = operation(
        &arguments,
        &[
            ("sources", Operation::Sources, &["deviceId", "applicationId"]),
            ("content", Operation::Content, &["deviceId", "applicationId", "sourceId"]),
            (
                "table",
                Operation::Table,
                &["deviceId", "applicationId", "sourceId", "table", "offset", "limit", "includeInternal"],
            ),
        ],
        &TrailMcpArgumentError::invalid().message,
    )?;
    let arguments: Arguments = decode(arguments, &keys)?;
    let source = arguments.source_id.as_deref().ok_or_else(TrailMcpArgumentError::invalid);
    let table = arguments.table.as_deref().ok_or_else(TrailMcpArgumentError::invalid);
    // What the operation needs is checked before a device is chosen for it.
    let (source, table) = match operation {
        Operation::Sources => ("", ""),
        Operation::Content => (source?, ""),
        Operation::Table => (source?, table?),
    };
    let device = context.device(arguments.device_id.as_deref())?;
    let application = &arguments.application_id;
    match operation {
        Operation::Sources => {
            let output = context.client.list_app_data_sources(&device, application).await?;
            answer(&format!("Found {} Trail App Data sources.", output.sources.len()), &output)
        }
        Operation::Content => {
            let output = context.client.read_app_data_content(&device, application, source).await?;
            answer(&format!("Read Trail App Data source {}.", output.source_id), &output)
        }
        Operation::Table => {
            let output = context
                .client
                .read_app_data_table(
                    &device,
                    application,
                    source,
                    table,
                    arguments.offset.unwrap_or(0),
                    arguments.limit.unwrap_or(DEFAULT_LIMIT),
                    arguments.include_internal.unwrap_or(false),
                )
                .await?;
            answer(&format!("Read {} Trail App Data table rows.", output.rows.len()), &output)
        }
    }
}
