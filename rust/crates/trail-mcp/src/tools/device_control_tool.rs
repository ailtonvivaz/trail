//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use serde_json::Value;

pub(crate) fn get_device_control() -> Tool {
    Tool {
        name: "get_device_control".into(),
        title: "Get device control".into(),
        description: "Reads which agent (CLI or MCP client) currently holds exclusive control of the device, or reports it free. Never opens a Session. To clear an active reservation use release_device_control.".into(),
        input_schema: schema::root_object(&[("deviceId", support::device_id_schema())], &[]),
        annotations: support::read_only_annotations("Get device control"),
        output_schema: Some(schema::root_object(&[("controller", controller_schema()),("deviceId", schema::string()),("metadata", common::response_metadata())], &["deviceId","metadata"])),
        meta: None,
    }
}

pub(crate) fn release_device_control() -> Tool {
    Tool {
        name: "release_device_control".into(),
        title: "Release device control".into(),
        description: "Clears the active agent's exclusive control reservation on the device immediately without locking it or ending its Session. Needs the user's yes: pass confirm: true only after they agreed.".into(),
        input_schema: schema::root_object(&[("deviceId", support::device_id_schema())], &[]),
        annotations: support::mutating_annotations("Release device control", true, true),
        output_schema: Some(schema::root_object(&[("deviceId", schema::string()),("metadata", common::response_metadata()),("previousController", controller_schema()),("released", schema::boolean())], &["deviceId","released","metadata"])),
        meta: None,
    }
}

fn controller_schema() -> Value {
    schema::object(
        &[
            ("active", schema::boolean()),
            (
                "client",
                schema::object(
                    &[
                        ("instanceId", schema::string()),
                        ("kind", schema::string()),
                        ("name", schema::string()),
                    ],
                    &["kind", "instanceId"],
                ),
            ),
            (
                "sinceMonotonicNanoseconds",
                schema::integer_range(Some(0), None),
            ),
        ],
        &["client", "active", "sinceMonotonicNanoseconds"],
    )
}
