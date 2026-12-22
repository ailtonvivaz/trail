//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;

pub(crate) fn show_device() -> Tool {
    Tool {
        name: "show_device".into(),
        title: "Show Device".into(),
        description: "Opens the device in Xcode 26's Simulator so a person can watch it on the host. Xcode 27 dropped Simulator and this fails there; Trail's own mirror is how a device is watched. Trail never opens Simulator on its own, and Trail input keeps working while it is open. This shows a device, it does not start one.".into(),
        input_schema: schema::root_object(&[("deviceId", support::device_id_schema())], &[]),
        annotations: support::mutating_annotations("Show Device", false, true),
        output_schema: Some(schema::root_object(&[("deviceId", schema::string()),("metadata", common::response_metadata())], &["deviceId","metadata"])),
        meta: None,
    }
}
