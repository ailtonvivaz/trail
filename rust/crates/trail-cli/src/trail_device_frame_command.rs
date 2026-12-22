use trail_args::{Arg, arguments};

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

