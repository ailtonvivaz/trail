//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;

pub(crate) fn delete_device() -> Tool {
    Tool {
        name: "delete_device".into(),
        title: "Delete a device".into(),
        description: "Turns a simulator or emulator off if it is on, then deletes it with its apps and data. Irreversible. Refused for a physical device (invalid_argument), while another Trail holds it (device_in_use) and while an agent or command works on it (device_in_use_by_this_trail). Needs the user's yes.".into(),
        input_schema: schema::root_object(&[("deviceId", support::device_id_schema())], &["deviceId"]),
        annotations: support::mutating_annotations("Delete a device", true, false),
        output_schema: Some(schema::root_object(&[("deviceID", schema::string()),("metadata", common::response_metadata())], &["deviceID","metadata"])),
        meta: None,
    }
}
