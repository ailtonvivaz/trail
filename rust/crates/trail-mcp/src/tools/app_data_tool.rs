//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::values::*;

pub(crate) fn get_app_data() -> Tool {
    Tool {
        name: "get_app_data".into(),
        title: "Get app data".into(),
        description: "Lists the data sources of an application (sources) and reads one as bounded, read-only content or table rows (content, table).".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("applicationId", schema::string()),("deviceId", support::device_id_schema()),("operation", schema::constant_string("sources"))], &["operation","applicationId"]),schema::object(&[("applicationId", schema::string()),("deviceId", support::device_id_schema()),("operation", schema::constant_string("content")),("sourceId", schema::string())], &["operation","applicationId","sourceId"]),schema::object(&[("applicationId", schema::string()),("deviceId", support::device_id_schema()),("includeInternal", schema::boolean()),("limit", schema::integer_range(Some(1), Some(100))),("offset", schema::integer_range(Some(0), None)),("operation", schema::constant_string("table")),("sourceId", schema::string()),("table", schema::string())], &["operation","applicationId","sourceId","table"])]),
        annotations: support::read_only_annotations("Get app data"),
        output_schema: Some(schema::root_any_of(vec![schema::object(&[("applicationId", schema::string()),("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("note", schema::string()),("sessionId", schema::string()),("sources", schema::array(schema::object(&[("kind", schema::enumeration(&values::<AppDataSourceKind>())),("name", schema::string()),("sourceId", schema::string())], &["kind","name","sourceId"]))),("truncated", schema::boolean())], &["deviceId","sessionId","generation","applicationId","sources","truncated","metadata"]),schema::object(&[("applicationId", schema::string()),("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("groups", schema::array(schema::object(&[("entries", schema::array(schema::object(&[("key", schema::string()),("truncated", schema::boolean()),("type", schema::string()),("value", schema::string())], &["key","value","truncated"]))),("name", schema::string()),("truncated", schema::boolean())], &["name","entries","truncated"]))),("kind", schema::enumeration(&["keyValue","tables"])),("metadata", common::response_metadata()),("note", schema::string()),("sessionId", schema::string()),("sourceId", schema::string()),("tables", schema::array(schema::object(&[("internal", schema::boolean()),("name", schema::string()),("rowCount", schema::integer_range(Some(0), None))], &["name","rowCount","internal"]))),("truncated", schema::boolean())], &["deviceId","sessionId","generation","applicationId","sourceId","kind","groups","tables","truncated","metadata"]),schema::object(&[("applicationId", schema::string()),("columns", schema::array(schema::string())),("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("note", schema::string()),("offset", schema::integer_range(Some(0), None)),("rows", schema::array(schema::array(schema::string()))),("sessionId", schema::string()),("sourceId", schema::string()),("table", schema::string()),("totalRows", schema::integer_range(Some(0), None)),("truncated", schema::boolean())], &["deviceId","sessionId","generation","applicationId","sourceId","table","columns","rows","totalRows","offset","truncated","metadata"])])),
        meta: None,
    }
}
