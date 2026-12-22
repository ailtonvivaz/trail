//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::values::*;
use serde_json::Value;

pub(crate) fn get_network_condition() -> Tool {
    Tool {
        name: "get_network_condition".into(),
        title: "Get Network condition".into(),
        description: "Reads the bandwidth, latency, loss, or offline condition of one Network traffic. Change it with set_network_condition.".into(),
        input_schema: schema::root_object(&[("operation", schema::constant_string("status")),("trafficId", schema::string())], &["trafficId"]),
        annotations: support::read_only_annotations("Get Network condition"),
        output_schema: Some(schema::root_object(&[("condition", condition_schema()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("trafficId", schema::string())], &["trafficId","condition","generation","metadata"])),
        meta: None,
    }
}

pub(crate) fn set_network_condition() -> Tool {
    Tool {
        name: "set_network_condition".into(),
        title: "Set Network condition".into(),
        description: "Applies, clears, or reconciles the bandwidth, latency, loss, or offline condition of one Network traffic. Presets: wifi, 4g, 3g, edge, offline, unlimited; custom takes explicit values.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("downKbps", schema::integer_range(Some(0), Some(100000000))),("latencyMs", schema::integer_range(Some(0), Some(600000))),("loss", schema::number_range(Some(0.0), Some(1.0))),("operation", schema::constant_string("apply")),("profile", schema::enumeration(&values::<NetworkConditionProfile>())),("trafficId", schema::string()),("upKbps", schema::integer_range(Some(0), Some(100000000)))], &["operation","trafficId","profile"]),schema::object(&[("operation", schema::constant_string("clear")),("trafficId", schema::string())], &["operation","trafficId"]),schema::object(&[("operation", schema::constant_string("reconcile")),("trafficId", schema::string())], &["operation","trafficId"])]),
        annotations: support::mutating_annotations("Set Network condition", false, true),
        output_schema: Some(schema::root_object(&[("condition", condition_schema()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("trafficId", schema::string())], &["trafficId","condition","generation","metadata"])),
        meta: None,
    }
}

pub(crate) fn export_network_flows() -> Tool {
    Tool {
        name: "export_network_flows".into(),
        title: "Export Network flows".into(),
        description: "Reads the retained request or response body of one flow (inline as text or base64 up to 128 KB, or written to an absolute path), or writes the traffic as a HAR file to an absolute path.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("direction", schema::enumeration(&values::<NetworkBodyDirection>())),("flowId", schema::string()),("operation", schema::constant_string("body")),("overwrite", schema::boolean()),("path", schema::described_string("Absolute destination path on this Mac.")),("raw", schema::described_boolean("Keep the bytes as captured instead of decoding gzip, deflate or br.")),("trafficId", schema::string())], &["operation","trafficId","flowId"]),schema::object(&[("operation", schema::constant_string("har")),("overwrite", schema::boolean()),("path", schema::described_string("Absolute destination path on this Mac.")),("trafficId", schema::string())], &["operation","trafficId","path"])]),
        annotations: support::mutating_annotations("Export Network flows", false, true),
        output_schema: Some(schema::root_any_of(vec![schema::object(&[("base64", schema::string()),("decodedEncodings", schema::bounded_array(schema::string(), 8)),("direction", schema::enumeration(&values::<NetworkBodyDirection>())),("flowId", schema::string()),("path", schema::string()),("reference", schema::object(&[("byteCount", schema::integer_range(Some(0), None)),("capturedCount", schema::integer_range(Some(0), None)),("charset", schema::string()),("contentEncoding", schema::string()),("filename", schema::string()),("mediaType", schema::string()),("sha256", schema::string()),("truncated", schema::boolean())], &["sha256","byteCount","capturedCount","truncated"])),("text", schema::string()),("trafficId", schema::string()),("undecodedEncoding", schema::string())], &["trafficId","flowId","direction","reference","decodedEncodings"]),schema::object(&[("byteCount", schema::integer_range(Some(0), None)),("path", schema::string()),("trafficId", schema::string())], &["trafficId","path","byteCount"])])),
        meta: None,
    }
}

fn condition_schema() -> Value {
    schema::object(
        &[
            ("downKbps", schema::integer_range(Some(0), None)),
            ("latencyMs", schema::integer_range(Some(0), None)),
            ("loss", schema::number_range(Some(0.0), Some(1.0))),
            ("offline", schema::boolean()),
            (
                "profile",
                schema::enumeration(&values::<NetworkConditionProfile>()),
            ),
            ("upKbps", schema::integer_range(Some(0), None)),
        ],
        &[
            "profile",
            "downKbps",
            "upKbps",
            "latencyMs",
            "loss",
            "offline",
        ],
    )
}
