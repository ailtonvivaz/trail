//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::values::*;
use serde_json::Value;
use serde_json::json;

pub(crate) fn get_device_frame() -> Tool {
    Tool {
        name: "get_device_frame".into(),
        title: "Get the device frame".into(),
        description: "Why a device's configuration has, or lacks, its physical frame: the state of the AVD's config.ini (available, frameDisabled, skinNotDeclared, skinPathMissing, noHardwareProfile, configUnreadable) and either repair (the config.ini lines Trail would write) or unrepairableReason (skinNotOnThisMac: no art for that hardware profile). When repair is present, Trail already shows the frame from that skin; only the Android Emulator's own window lacks it. Fix it with repair_device_frame.".into(),
        input_schema: schema::as_root(json!({"additionalProperties": false,"properties": json!({"deviceId": support::device_id_schema(),"operation": schema::constant_string("diagnose")}),"required": [],"type": "object"})),
        annotations: support::read_only_annotations("Get the device frame"),
        output_schema: Some(schema::root_object(&[("applied", schema::boolean()),("backupPath", schema::string()),("diagnosis", diagnosis_schema()),("metadata", common::response_metadata())], &["diagnosis","metadata"])),
        meta: None,
    }
}

pub(crate) fn repair_device_frame() -> Tool {
    Tool {
        name: "repair_device_frame".into(),
        title: "Repair the device frame".into(),
        description: "Plans the frame repair, or with apply true carries it out: copies Android Studio's art (downloaded from AOSP, pinned and hash-checked) to skinPath, copies config.ini beside itself (backupPath) and writes the skin lines; the Emulator's window shows the frame on its next boot. It writes a file of the user's, so apply only when the user asked for the repair. Read the state first with get_device_frame.".into(),
        input_schema: schema::as_root(json!({"additionalProperties": false,"properties": json!({"apply": schema::described_boolean("repair only: true writes (after a backup); omitted or false returns the plan."),"deviceId": support::device_id_schema(),"operation": schema::constant_string("repair")}),"required": [],"type": "object"})),
        annotations: support::mutating_annotations("Repair the device frame", false, true),
        output_schema: Some(schema::root_object(&[("applied", schema::boolean()),("backupPath", schema::string()),("diagnosis", diagnosis_schema()),("metadata", common::response_metadata())], &["diagnosis","metadata"])),
        meta: None,
    }
}

fn diagnosis_schema() -> Value {
    schema::object(
        &[
            ("declaredSkinPath", schema::string()),
            ("deviceId", schema::string()),
            ("hardwareModel", schema::string()),
            (
                "repair",
                schema::object(
                    &[
                        ("artSource", schema::string()),
                        ("configPath", schema::string()),
                        ("lines", schema::array(schema::string())),
                        ("skinPath", schema::string()),
                    ],
                    &["configPath", "lines", "skinPath"],
                ),
            ),
            (
                "state",
                schema::enumeration(&values::<DeviceShellFrameState>()),
            ),
            (
                "unrepairableReason",
                schema::enumeration(&values::<DeviceShellFrameUnrepairableReason>()),
            ),
        ],
        &["deviceId", "state"],
    )
}
