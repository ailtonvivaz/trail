//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, ToolSplit, answer, refuse};
use crate::values::*;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use serde_json::json;
use trail_client_models::{
    DeviceShellFrameDiagnosis, DeviceShellFrameRepairReport, DeviceShellFrameState, ResponseMetadata,
};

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
            ("state", schema::enumeration(&values::<DeviceShellFrameState>())),
            ("unrepairableReason", schema::enumeration(&values::<DeviceShellFrameUnrepairableReason>())),
        ],
        &["deviceId", "state"],
    )
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.split("get_device_frame", ToolSplit::of(&["diagnose"]).without(&["apply"]), run);
    handlers.split("repair_device_frame", ToolSplit::of(&["repair"]), run);
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    device_id: Option<String>,
    operation: String,
    apply: Option<bool>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Output<'a> {
    diagnosis: &'a DeviceShellFrameDiagnosis,
    #[serde(skip_serializing_if = "Option::is_none")]
    applied: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    backup_path: Option<&'a str>,
    metadata: &'a ResponseMetadata,
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: Arguments = decode(arguments, &["deviceId", "operation", "apply"])?;
    let repair = match arguments.operation.as_str() {
        "diagnose" => false,
        "repair" => true,
        _ => return refuse("operation must be diagnose or repair."),
    };
    if !repair && arguments.apply.is_some() {
        return refuse("apply applies only to operation repair.");
    }
    let device = context.device(arguments.device_id.as_deref())?;
    if repair {
        let report = context.client.repair_device_frame(&device, arguments.apply.unwrap_or(false)).await?;
        answer(
            &repair_summary(&report),
            &Output {
                diagnosis: &report.diagnosis,
                applied: Some(report.applied),
                backup_path: report.backup_path.as_deref(),
                metadata: &report.metadata,
            },
        )
    } else {
        let report = context.client.diagnose_device_frame(&device).await?;
        answer(
            &summary(&report.diagnosis),
            &Output { diagnosis: &report.diagnosis, applied: None, backup_path: None, metadata: &report.metadata },
        )
    }
}

fn summary(diagnosis: &DeviceShellFrameDiagnosis) -> String {
    let device = &diagnosis.device_id;
    let state = diagnosis.state.as_str();
    match (diagnosis.state, &diagnosis.repair) {
        (DeviceShellFrameState::Available, _) => format!("{device} has its frame."),
        (DeviceShellFrameState::FrameDisabled, _) => {
            format!("{device} has its frame turned off in the AVD's settings; Trail leaves it off.")
        }
        (_, Some(plan)) if plan.art_source.is_none() => format!(
            "{device}: Trail shows its frame from {}; the Emulator's window has none ({state}); repairable: apply writes {} lines to {}.",
            plan.skin_path,
            plan.lines.len(),
            plan.config_path
        ),
        (_, Some(plan)) => format!(
            "{device}: Trail shows its frame once Android Studio's art is downloaded (on demand, offline it stays frameless); the Emulator's window has none ({state}); repairable: apply copies the art to {} and writes {} lines to {}.",
            plan.skin_path,
            plan.lines.len(),
            plan.config_path
        ),
        (_, None) => {
            let reason = diagnosis.unrepairable_reason.as_ref().map_or("unknown", |reason| reason.as_str());
            format!("{device} has no frame ({state}); not repairable here ({reason}).")
        }
    }
}

fn repair_summary(report: &DeviceShellFrameRepairReport) -> String {
    let diagnosis = &report.diagnosis;
    if report.applied {
        format!(
            "Repaired {}: the Emulator's window shows the frame on its next boot. Backup: {}.",
            diagnosis.device_id,
            report.backup_path.as_deref().unwrap_or_default()
        )
    } else if diagnosis.repair.is_some() {
        summary(diagnosis) + " Nothing written (apply was not true)."
    } else {
        summary(diagnosis) + " Nothing written."
    }
}
