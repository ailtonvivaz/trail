//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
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
        description: "Writes text to the clipboard of a Trail device, replacing what it held."
            .into(),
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
            &[
                "deviceID",
                "sessionID",
                "generation",
                "metadata",
                "byteCount",
            ],
        )),
        meta: None,
    }
}
