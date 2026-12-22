//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::values::*;

pub(crate) fn get_logs() -> Tool {
    Tool {
        name: "get_logs".into(),
        title: "Get Logs".into(),
        description: "Reads one finite, bounded log backfill for a device or application. For a React Native app with Metro running, entries also include its JavaScript console and uncaught errors (source \"javascript\", with console type and stack); pass source to read one source only (\"javascript\" needs scope \"application\").".into(),
        input_schema: schema::root_object(&[("applicationId", schema::string()),("deviceId", support::device_id_schema()),("limit", schema::integer_range(Some(1), Some(200))),("lookbackSeconds", schema::integer_range(Some(1), Some(300))),("scope", schema::enumeration(&values::<LogBackfillScope>())),("source", schema::enumeration(&values::<LogSource>()))], &["scope"]),
        annotations: support::read_only_annotations("Get Logs"),
        output_schema: Some(schema::root_object(&[("applicationId", schema::string()),("coverageStart", schema::string()),("deviceId", schema::string()),("diagnostics", common::diagnostics()),("droppedLineCount", schema::integer_range(Some(0), None)),("entries", schema::bounded_array(schema::object(&[("category", schema::string()),("javascript", schema::object(&[("consoleType", schema::string()),("isException", schema::boolean()),("stack", schema::bounded_array(schema::object(&[("column", schema::integer()),("functionName", schema::string()),("internal", schema::boolean()),("line", schema::integer()),("url", schema::string())], &["internal"]), 32))], &["isException","stack"])),("message", schema::bounded_string(131072)),("process", schema::string()),("processId", schema::integer()),("raw", schema::bounded_string(262144)),("severity", schema::enumeration(&values::<LogSeverity>())),("source", schema::enumeration(&values::<LogSource>())),("sourceLevel", schema::string()),("sourceTimestamp", schema::string()),("subsystem", schema::string()),("tag", schema::string()),("threadId", schema::integer())], &["raw","severity","message","source"]), 200)),("generation", schema::integer_range(Some(0), None)),("limit", schema::integer()),("lookbackSeconds", schema::integer()),("metadata", common::response_metadata()),("scope", schema::enumeration(&values::<LogBackfillScope>())),("sessionId", schema::string()),("source", schema::enumeration(&values::<LogSource>())),("truncated", schema::boolean())], &["deviceId","sessionId","generation","scope","limit","lookbackSeconds","entries","truncated","droppedLineCount","diagnostics","metadata"])),
        meta: None,
    }
}

pub(crate) fn export_logs() -> Tool {
    Tool {
        name: "export_logs".into(),
        title: "Export Logs".into(),
        description: "Writes a physical iPhone's own log archive (.logarchive) into destinationDirectory (absolute path). It takes tens of seconds and can produce hundreds of MB; other devices answer physical_unsupported. get_logs only returns what Trail has already seen of a physical iPhone's log; use this for older lines.".into(),
        input_schema: schema::root_object(&[("destinationDirectory", schema::string()),("deviceId", support::device_id_schema()),("lookbackSeconds", schema::integer_range(Some(1), None))], &["destinationDirectory"]),
        annotations: support::mutating_annotations("Export Logs", false, false),
        output_schema: Some(schema::root_object(&[("bytes", schema::integer_range(Some(0), None)),("durationMilliseconds", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("path", schema::string())], &["path","bytes","durationMilliseconds","metadata"])),
        meta: None,
    }
}
