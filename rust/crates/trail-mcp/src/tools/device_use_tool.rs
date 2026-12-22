//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::values::*;
use serde_json::Value;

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
        description: "Asks the other Trail on this Mac that holds the device (device_in_use) to let it go: that Trail's Session ends and Trail opens the device here; previousHolder says who had it, absent when it was free. Needs the user's yes: pass confirm: true only after they agreed.".into(),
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
