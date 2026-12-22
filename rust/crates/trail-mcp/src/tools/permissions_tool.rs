//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::common;
use crate::result::ToolFailure;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, ToolSplit, answer, operation, refuse};
use crate::values::*;
use serde::Deserialize;
use serde_json::Value;
use serde_json::json;
use trail_api as api;
use trail_client_models::PermissionKind;

pub(crate) fn list_permissions() -> Tool {
    Tool {
        name: "list_permissions".into(),
        title: "List app permissions".into(),
        description: "Lists application permissions on a device. Change them with set_permission or reset_permissions."
            .into(),
        input_schema: schema::as_root(
            json!({"additionalProperties": false,"properties": json!({"applicationId": schema::string(),"bundleId": schema::string(),"deviceId": support::device_id_schema(),"operation": schema::constant_string("list")}),"required": [],"type": "object"}),
        ),
        annotations: support::read_only_annotations("List app permissions"),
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
            &["deviceID", "sessionID", "generation", "bundleID", "permissions", "metadata"],
        )),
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
            &["deviceID", "sessionID", "generation", "bundleID", "permissions", "metadata"],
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
            &["deviceID", "sessionID", "generation", "bundleID", "permissions", "metadata"],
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
                        ("impact", schema::enumeration(&["none", "app-restart", "springboard-restart"])),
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
        &["kind", "label", "status", "settableStatuses", "nativeIdentifiers", "impacts"],
    ))
}

fn status_schema() -> Value {
    schema::enumeration(&values::<PermissionStatus>())
}

fn kind_schema() -> Value {
    schema::enumeration(&values::<PermissionKind>())
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.split("list_permissions", ToolSplit::of(&["list"]), run);
    handlers.split("set_permission", ToolSplit::of(&["set"]), run);
    handlers.split("reset_permissions", ToolSplit::of(&["reset"]), run);
}

#[derive(Clone, Copy)]
enum Operation {
    List,
    Set,
    Reset,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    device_id: Option<String>,
    application_id: Option<String>,
    /// The name `applicationId` had before.
    bundle_id: Option<String>,
    kind: Option<PermissionKind>,
    status: Option<api::PermissionStatus>,
}

impl Arguments {
    fn application(&self) -> Result<&str, ToolFailure> {
        match (&self.application_id, &self.bundle_id) {
            (Some(id), None) | (None, Some(id)) => Ok(id),
            (Some(id), Some(other)) if id == other => Ok(id),
            (None, None) => refuse("Missing required argument: applicationId."),
            _ => refuse("Give applicationId or bundleId, not two different apps."),
        }
    }
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let (operation, keys) = operation(
        &arguments,
        &[
            ("list", Operation::List, &["deviceId", "applicationId", "bundleId"]),
            ("set", Operation::Set, &["deviceId", "applicationId", "bundleId", "kind", "status"]),
            ("reset", Operation::Reset, &["deviceId", "applicationId", "bundleId"]),
        ],
        "Permission operation must be list, set, or reset.",
    )?;
    let arguments: Arguments = decode(arguments, &keys)?;
    let device = context.device(arguments.device_id.as_deref())?;
    match operation {
        Operation::List => {
            let output = context.client.list_app_permissions(&device, arguments.application()?).await?;
            answer(&format!("Listed permissions for {}.", output.bundle_id), &output)
        }
        Operation::Set => {
            let (Some(kind), Some(status)) = (arguments.kind, arguments.status) else {
                return refuse("Permission set requires kind and status.");
            };
            let output = context.client.set_app_permission(&device, arguments.application()?, kind, status).await?;
            answer(&format!("Set {} permission for {}.", kind.as_str(), output.bundle_id), &output)
        }
        Operation::Reset => {
            let output = context.client.reset_app_permissions(&device, arguments.application()?).await?;
            answer(&format!("Reset permissions for {}.", output.bundle_id), &output)
        }
    }
}
