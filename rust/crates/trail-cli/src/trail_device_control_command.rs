use async_trait::async_trait;
use trail_args::{Arg, arguments};

use crate::environment::CommandEnvironment;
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

#[async_trait]
impl TrailRun for DeviceControlGetCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let state = environment.device_control(&selected).await?;
            let human = match &state.controller {
                Some(controller) => {
                    format!("{} is controlled by {}.", state.device_id, device_driver_label(controller))
                }
                None => format!("{} is free.", state.device_id),
            };
            output.success("devices.control.get", &state, self.json, &human)
        }
        .await;
        output.finish("devices.control.get", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for DeviceControlReleaseCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            if !self.confirmation.confirm {
                let current = environment.device_control(&selected).await?;
                if let Some(controller) = &current.controller {
                    let holder = device_driver_label(controller);
                    return Err(confirmation_required(
                        &format!("Releasing device control held by {holder} needs your confirmation."),
                        "device_control_release",
                        format!(
                            "Releasing control on {} clears {holder}'s exclusive reservation immediately.",
                            current.device_id
                        ),
                    )
                    .into());
                }
            }
            let receipt = environment.release_device_control(&selected).await?;
            let human = match &receipt.previous_controller {
                Some(previous) if receipt.released => {
                    format!("Released control of {} from {}.", receipt.device_id, device_driver_label(previous))
                }
                _ => format!("{} was already free.", receipt.device_id),
            };
            output.success("devices.control.release", &receipt, self.json, &human)
        }
        .await;
        output.finish("devices.control.release", self.json, outcome)
    }
}
