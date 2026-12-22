use trail_args::{Arg, arguments};

use crate::*;

/// Reads or releases exclusive single-agent control on a device.
pub struct DeviceControlCommand;

impl DeviceControlCommand {
    pub fn command() -> Command {
        Command::new("control")
            .about("Show or release exclusive agent control of a device.")
            .discussion("At most one agent (CLI or MCP client) controls a device at a time. `get` shows which agent currently holds control, or that the device is free. `release` clears an active agent's control reservation immediately (the CLI twin of Take Over in Trail Desktop and Trail Remote) without locking the device for humans.")
            .subcommand(DeviceControlGetCommand::command())
            .subcommand(DeviceControlReleaseCommand::command())
            .default_subcommand("get")
    }
}

arguments! {
    pub struct DeviceControlGetCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl DeviceControlGetCommand {
    pub fn command() -> Command {
        Command::new("get")
            .about("Show which agent currently holds exclusive control of the device. Read-only.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct DeviceControlReleaseCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
        confirmation: TrailConfirmationOptions,
    }
}

impl DeviceControlReleaseCommand {
    pub fn command() -> Command {
        Command::new("release")
            .about("Release the active agent's exclusive control reservation on the device.")
            .discussion("Immediately clears the controlling agent's reservation and restores free control. Needs --confirm when releasing another client's active reservation.")
            .parses::<Self>()
    }
}

