//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::values::*;
use serde_json::Value;
use serde_json::json;

pub(crate) fn list_permissions() -> Tool {
    Tool {
        name: "list_permissions".into(),
        title: "List app permissions".into(),
        description: "Lists application permissions on a device. Change them with set_permission or reset_permissions.".into(),
        input_schema: schema::as_root(json!({"additionalProperties": false,"properties": json!({"applicationId": schema::string(),"bundleId": schema::string(),"deviceId": support::device_id_schema(),"operation": schema::constant_string("list")}),"required": [],"type": "object"})),
        annotations: support::read_only_annotations("List app permissions"),
        output_schema: Some(schema::root_object(&[("bundleID", schema::string()),("deviceID", schema::string()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("note", schema::string()),("permissions", permissions_schema()),("sessionID", schema::string())], &["deviceID","sessionID","generation","bundleID","permissions","metadata"])),
        meta: None,
    }
}

pub(crate) fn set_permission() -> Tool {
    Tool {
        name: "set_permission".into(),
        title: "Set app permission".into(),
        description: "Grants or revokes application permissions on a device.".into(),
        input_schema: schema::root_object(
            &[
                ("applicationId", schema::string()),
                ("bundleId", schema::string()),
                ("deviceId", support::device_id_schema()),
                ("kind", kind_schema()),
                ("operation", schema::constant_string("set")),
                ("status", status_schema()),
            ],
            &["kind", "status"],
        ),
        annotations: support::mutating_annotations("Set app permission", false, true),
        output_schema: Some(schema::root_object(
            &[
                ("bundleID", schema::string()),
                ("deviceID", schema::string()),
                ("generation", schema::integer_range(Some(0), None)),
                ("metadata", common::response_metadata()),
                ("note", schema::string()),
                ("permissions", permissions_schema()),
                ("sessionID", schema::string()),
            ],
            &[
                "deviceID",
                "sessionID",
                "generation",
                "bundleID",
                "permissions",
                "metadata",
            ],
        )),
        meta: None,
    }
}

pub(crate) fn reset_permissions() -> Tool {
    Tool {
        name: "reset_permissions".into(),
        title: "Reset app permissions".into(),
        description: "Resets all permissions of an application on a device.".into(),
        input_schema: schema::as_root(
            json!({"additionalProperties": false,"properties": json!({"applicationId": schema::string(),"bundleId": schema::string(),"deviceId": support::device_id_schema(),"operation": schema::constant_string("reset")}),"required": [],"type": "object"}),
        ),
        annotations: support::mutating_annotations("Reset app permissions", true, true),
        output_schema: Some(schema::root_object(
            &[
                ("bundleID", schema::string()),
                ("deviceID", schema::string()),
                ("generation", schema::integer_range(Some(0), None)),
                ("metadata", common::response_metadata()),
                ("note", schema::string()),
                ("permissions", permissions_schema()),
                ("sessionID", schema::string()),
            ],
            &[
                "deviceID",
                "sessionID",
                "generation",
                "bundleID",
                "permissions",
                "metadata",
            ],
        )),
        meta: None,
    }
}

fn permissions_schema() -> Value {
    schema::array(schema::object(
        &[
            (
                "impacts",
                schema::array(schema::object(
                    &[
                        (
                            "impact",
                            schema::enumeration(&["none", "app-restart", "springboard-restart"]),
                        ),
                        ("status", status_schema()),
                    ],
                    &["status", "impact"],
                )),
            ),
            ("kind", kind_schema()),
            ("label", schema::string()),
            ("nativeIdentifiers", schema::array(schema::string())),
            ("note", schema::string()),
            ("settableStatuses", schema::array(status_schema())),
            ("status", status_schema()),
        ],
        &[
            "kind",
            "label",
            "status",
            "settableStatuses",
            "nativeIdentifiers",
            "impacts",
        ],
    ))
}

fn status_schema() -> Value {
    schema::enumeration(&values::<PermissionStatus>())
}

fn kind_schema() -> Value {
    schema::enumeration(&values::<PermissionKind>())
}
