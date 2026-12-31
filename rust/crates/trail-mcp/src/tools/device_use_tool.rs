//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, ToolSplit, answer};
use crate::values::*;
use serde::Deserialize;
use serde_json::Value;
use trail_base::this_host;
use trail_client::device_use_failure;

pub(crate) fn use_device() -> Tool {
    Tool {
        name: "use_device".into(),
        title: "Use a device".into(),
        description: "Keeps a connected physical device open (usage.state inUse) until release_device, also across a lost cable or network. A directed command opens and releases the device by itself, so use this only to keep it open. Simulators and emulators use start_device.".into(),
        input_schema: schema::root_object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("use"))], &["deviceId"]),
        annotations: support::mutating_annotations("Use a device", false, true),
        output_schema: Some(schema::root_object(&[("deviceID", schema::string()),("metadata", common::response_metadata()),("previousHolder", previous_holder_schema()),("released", schema::boolean()),("usage", usage_schema())], &["deviceID","metadata"])),
        meta: None,
    }
}

pub(crate) fn prepare_device() -> Tool {
    Tool {
        name: "prepare_device".into(),
        title: "Prepare an iPhone".into(),
        description: "When run_doctor reports a missing developer disk image, use Xcode on a Mac to mount it on a connected iPhone and reopen the Session. This interrupts other clients. Pass confirm: true only after the user agrees.".into(),
        input_schema: schema::root_object(&[("deviceId", support::device_id_schema())], &["deviceId"]),
        annotations: support::mutating_annotations("Prepare an iPhone", true, false),
        output_schema: Some(schema::root_object(&[("deviceID", schema::string()), ("metadata", common::response_metadata())], &["deviceID", "metadata"])),
        meta: None,
    }
}

pub(crate) fn release_device() -> Tool {
    Tool {
        name: "release_device".into(),
        title: "Release a device".into(),
        description: "Stops using a physical device and interrupts every other client of the device (their commands fail with device_not_ready, reason use_stopped). Needs the user's yes: pass confirm: true only after they agreed.".into(),
        input_schema: schema::root_object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("release"))], &["deviceId"]),
        annotations: support::mutating_annotations("Release a device", true, true),
        output_schema: Some(schema::root_object(&[("deviceID", schema::string()),("metadata", common::response_metadata()),("previousHolder", previous_holder_schema()),("released", schema::boolean()),("usage", usage_schema())], &["deviceID","metadata"])),
        meta: None,
    }
}

pub(crate) fn take_over_device() -> Tool {
    Tool {
        name: "take_over_device".into(),
        title: "Take over a device".into(),
        description: concat!("Asks the other Trail on ", this_host!(), " that holds the device (device_in_use) to let it go: that Trail's Session ends and Trail opens the device here; previousHolder says who had it, absent when it was free. Needs the user's yes: pass confirm: true only after they agreed.").into(),
        input_schema: schema::root_object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("take_over"))], &["deviceId"]),
        annotations: support::mutating_annotations("Take over a device", true, false),
        output_schema: Some(schema::root_object(&[("deviceID", schema::string()),("metadata", common::response_metadata()),("previousHolder", previous_holder_schema()),("released", schema::boolean()),("usage", usage_schema())], &["deviceID","metadata"])),
        meta: None,
    }
}

fn previous_holder_schema() -> Value {
    schema::object(
        &[
            ("buildIdentity", schema::string()),
            ("dataHome", schema::string()),
            ("executable", schema::string()),
            ("processID", schema::integer()),
            ("sinceMilliseconds", schema::integer()),
        ],
        &["processID", "dataHome", "sinceMilliseconds"],
    )
}

fn usage_schema() -> Value {
    schema::object(
        &[
            ("activeOperations", schema::integer_range(Some(0), None)),
            (
                "clients",
                schema::array(schema::object(
                    &[
                        ("active", schema::boolean()),
                        ("instanceId", schema::string()),
                        ("kind", schema::string()),
                        ("name", schema::string()),
                    ],
                    &["kind", "instanceId", "active"],
                )),
            ),
            ("failureCode", schema::string()),
            ("failureReason", schema::string()),
            ("requested", schema::boolean()),
            ("state", schema::enumeration(&values::<DeviceUsageState>())),
        ],
        &["state", "requested", "activeOperations", "clients"],
    )
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.split("use_device", ToolSplit::of(&["use"]), run);
    handlers.split("prepare_device", ToolSplit::of(&["prepare"]).without(&["operation"]), run);
    handlers.split("release_device", ToolSplit::of(&["release"]), run);
    handlers.split("take_over_device", ToolSplit::of(&["take_over"]), run);
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum Operation {
    Use,
    Prepare,
    Release,
    TakeOver,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    operation: Operation,
    device_id: String,
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: Arguments = decode(arguments, &["operation", "deviceId"])?;
    let device = &arguments.device_id;
    match arguments.operation {
        Operation::Use => {
            let receipt = context.client.use_device(device).await?;
            if let Some(failure) = device_use_failure(&receipt) {
                return Err(failure.into());
            }
            answer(&format!("{} is in use.", receipt.device_id), &receipt)
        }
        Operation::Prepare => {
            let receipt = context.client.prepare_device(device).await?;
            answer(&format!("Prepared {}.", receipt.device_id), &receipt)
        }
        Operation::Release => {
            let receipt = context.client.release_device(device).await?;
            let text = if receipt.released {
                format!("Stopped using {}.", receipt.device_id)
            } else {
                format!("{} was not in use.", receipt.device_id)
            };
            answer(&text, &receipt)
        }
        Operation::TakeOver => {
            let receipt = context.client.take_over_device(device).await?;
            let text = match &receipt.previous_holder {
                Some(holder) => {
                    format!("{} is yours now; the Trail at {} let it go.", receipt.device_id, holder.data_home)
                }
                None => format!("{} was free; nothing to take over.", receipt.device_id),
            };
            answer(&text, &receipt)
        }
    }
}
