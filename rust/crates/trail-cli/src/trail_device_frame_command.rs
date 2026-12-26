use async_trait::async_trait;
use trail_args::{Arg, arguments};
use trail_base::{THIS_HOST, this_host};
use trail_client_models::{
    DeviceShellFrameDiagnosis, DeviceShellFrameRepairReport, DeviceShellFrameState, DeviceShellFrameUnrepairableReason,
};

use crate::environment::CommandEnvironment;
use crate::*;

/// `trail devices frame`: why a device has, or lacks, its physical frame, and the repair.
pub struct DeviceFrameCommand;

impl DeviceFrameCommand {
    pub fn command() -> Command {
        Command::new("frame")
            .about("Explain and repair a device's missing physical frame.")
            .discussion("An Android Virtual Device created with `avdmanager create avd` has no skin lines in its config.ini. Trail still shows its frame, from the SDK's skin for the AVD's hardware profile, without writing anything; the Emulator's own window has none. `diagnose` says which case applies; `repair` shows the lines that give the Emulator its frame too and, with --apply, writes them after a backup of config.ini beside it.")
            .subcommand(DeviceFrameDiagnoseCommand::command())
            .subcommand(DeviceFrameRepairCommand::command())
            .default_subcommand("diagnose")
    }
}

arguments! {
    pub struct DeviceFrameDiagnoseCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl DeviceFrameDiagnoseCommand {
    pub fn command() -> Command {
        Command::new("diagnose")
            .about("Say why the device has, or lacks, its physical frame. Read-only.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct DeviceFrameRepairCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        apply: bool = Arg::flag().help("Write the lines (after a backup). Without it, only print the plan."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl DeviceFrameRepairCommand {
    pub fn command() -> Command {
        Command::new("repair")
            .about("Show, or with --apply write, the lines that give the Emulator's window its frame.")
            .discussion("Without --apply nothing is written: the plan is printed. With --apply the AVD's config.ini is copied beside itself (config.ini.trail-backup-<time>) and its skin lines are written; the Emulator's own window shows the frame on its next boot.")
            .parses::<Self>()
    }
}

/// One Doctor line per device whose configuration lacks its frame, under its platform's line.
pub(crate) fn shell_frame_advisory_line(diagnosis: &DeviceShellFrameDiagnosis) -> String {
    let state = shell_frame_state_text(diagnosis.state);
    let device = &diagnosis.device_id;
    if !diagnosis.trail_shows_frame() {
        return format!("  {device}: no frame ({state}); {}", shell_frame_unrepairable_text(diagnosis));
    }
    let shows = if diagnosis.repair.as_ref().is_none_or(|plan| plan.art_source.is_none()) {
        "Trail shows its frame"
    } else {
        "Trail shows its frame once Android Studio's art is downloaded"
    };
    format!(
        "  {device}: {shows}; the Emulator's window has none ({state}); repair: trail devices frame repair --device {device} --apply"
    )
}

pub(crate) fn shell_frame_diagnosis_lines(diagnosis: &DeviceShellFrameDiagnosis) -> Vec<String> {
    let device = &diagnosis.device_id;
    match diagnosis.state {
        DeviceShellFrameState::Available => return vec![format!("{device}: frame available.")],
        DeviceShellFrameState::FrameDisabled => {
            return vec![format!(
                "{device}: frame turned off in the AVD's settings (skin.path={}); Trail leaves it off.",
                diagnosis.declared_skin_path.as_deref().unwrap_or("")
            )];
        }
        _ => {}
    }
    let state = shell_frame_state_text(diagnosis.state);
    let Some(plan) = &diagnosis.repair else {
        return vec![
            format!("{device}: no frame — {state}."),
            format!("Not repairable here: {}.", shell_frame_unrepairable_text(diagnosis)),
        ];
    };
    let repair = format!("`trail devices frame repair --device {device} --apply`");
    let mut lines = match &plan.art_source {
        None => vec![
            format!(
                "{device}: Trail shows the frame from {}; the Emulator's own window has none — {state}.",
                plan.skin_path
            ),
            format!("To give the Emulator its frame too, {repair} writes to {}:", plan.config_path),
        ],
        Some(source) => vec![
            format!(
                "{device}: Trail shows the frame once Android Studio's art is downloaded (on demand, from {source}); the Emulator's own window has none — {state}."
            ),
            format!(
                "To give the Emulator its frame too, {repair} copies that art to {} and writes to {}:",
                plan.skin_path, plan.config_path
            ),
        ],
    };
    lines.extend(plan.lines.iter().map(|line| format!("  {line}")));
    lines
}

pub(crate) fn shell_frame_repair_lines(report: &DeviceShellFrameRepairReport, apply_requested: bool) -> Vec<String> {
    let diagnosis = &report.diagnosis;
    if report.applied {
        return vec![
            format!("Repaired {}: the Emulator's window shows the frame on its next boot.", diagnosis.device_id),
            format!("Backup of the previous config.ini: {}", report.backup_path.as_deref().unwrap_or("")),
        ];
    }
    let mut lines = shell_frame_diagnosis_lines(diagnosis);
    if !diagnosis.needs_attention() {
        lines.push("Nothing written.".to_owned());
    } else if diagnosis.repair.is_some() && !apply_requested {
        lines.push("Nothing written. Run again with --apply to write it.".to_owned());
    }
    lines
}

fn shell_frame_state_text(state: DeviceShellFrameState) -> &'static str {
    match state {
        DeviceShellFrameState::Available => "frame available",
        DeviceShellFrameState::FrameDisabled => "frame turned off in the AVD's settings",
        DeviceShellFrameState::SkinNotDeclared => "config.ini declares no skin",
        DeviceShellFrameState::SkinPathMissing => concat!("the declared skin is not on ", this_host!()),
        DeviceShellFrameState::NoHardwareProfile => "config.ini has no hardware profile (hw.device.name)",
        DeviceShellFrameState::ConfigUnreadable => "config.ini could not be read",
    }
}

fn shell_frame_unrepairable_text(diagnosis: &DeviceShellFrameDiagnosis) -> String {
    match diagnosis.unrepairable_reason {
        Some(DeviceShellFrameUnrepairableReason::SkinNotOnThisMac) => format!(
            "no skin artwork for {}, neither on {THIS_HOST} nor in Android Studio's public art",
            diagnosis.hardware_model.as_deref().unwrap_or("this device")
        ),
        Some(DeviceShellFrameUnrepairableReason::NoHardwareProfile) => {
            "no hardware profile to pick a skin by".to_owned()
        }
        Some(DeviceShellFrameUnrepairableReason::ConfigUnreadable) => "config.ini could not be read".to_owned(),
        None => "no repair".to_owned(),
    }
}

#[async_trait]
impl TrailRun for DeviceFrameDiagnoseCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let report = environment.diagnose_device_frame(&selected).await?;
            let human = shell_frame_diagnosis_lines(&report.diagnosis).join("\n");
            output.success("device.frame.diagnose", &report, self.json, &human)
        }
        .await;
        output.finish("device.frame.diagnose", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for DeviceFrameRepairCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let report = environment.repair_device_frame(&selected, self.apply).await?;
            let human = shell_frame_repair_lines(&report, self.apply).join("\n");
            output.success("device.frame.repair", &report, self.json, &human)
        }
        .await;
        output.finish("device.frame.repair", self.json, outcome)
    }
}

#[cfg(test)]
mod tests {
    use trail_client_models::{DeviceShellFrameRepairPlan, ResponseMetadata, TrailProtocolVersion};

    use super::*;

    fn diagnosis(
        repair: Option<DeviceShellFrameRepairPlan>,
        unrepairable_reason: Option<DeviceShellFrameUnrepairableReason>,
    ) -> DeviceShellFrameDiagnosis {
        DeviceShellFrameDiagnosis {
            device_id: "android-emulator:Trail".to_owned(),
            state: DeviceShellFrameState::SkinNotDeclared,
            hardware_model: Some("pixel_8".to_owned()),
            declared_skin_path: None,
            repair,
            unrepairable_reason,
        }
    }

    #[test]
    fn an_unapplied_plan_prints_the_lines_and_says_nothing_was_written() {
        let plan = DeviceShellFrameRepairPlan {
            config_path: "/avd/Trail.avd/config.ini".to_owned(),
            lines: vec![
                "skin.dynamic=yes".to_owned(),
                "skin.name=pixel_8".to_owned(),
                "skin.path=/sdk/skins/pixel_8".to_owned(),
            ],
            skin_path: "/sdk/skins/pixel_8".to_owned(),
            art_source: None,
        };
        let diagnosis = diagnosis(Some(plan), None);
        let report = DeviceShellFrameRepairReport {
            diagnosis: diagnosis.clone(),
            applied: false,
            backup_path: None,
            metadata: ResponseMetadata {
                protocol_version: TrailProtocolVersion::CURRENT,
                correlation_id: "c".to_owned(),
            },
        };
        let lines = shell_frame_repair_lines(&report, false);
        assert!(lines.contains(&"  skin.path=/sdk/skins/pixel_8".to_owned()), "{lines:?}");
        assert_eq!(lines.last().map(String::as_str), Some("Nothing written. Run again with --apply to write it."));
        assert!(
            shell_frame_advisory_line(&diagnosis)
                .ends_with("repair: trail devices frame repair --device android-emulator:Trail --apply")
        );
    }

    #[test]
    fn art_missing_from_this_computer_is_explained_never_offered_as_a_repair() {
        let diagnosis = diagnosis(None, Some(DeviceShellFrameUnrepairableReason::SkinNotOnThisMac));
        let lines = shell_frame_diagnosis_lines(&diagnosis);
        assert!(lines.last().is_some_and(|line| line.contains("no skin artwork for pixel_8")), "{lines:?}");
        assert!(!shell_frame_advisory_line(&diagnosis).contains("--apply"));
    }
}
