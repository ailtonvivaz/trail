use async_trait::async_trait;
use trail_args::{Arg, arguments};
use trail_client_models::DeviceRotationLockState;

use crate::environment::CommandEnvironment;
use crate::*;

pub struct RotationCommand;

impl RotationCommand {
    pub fn command() -> Command {
        Command::new("rotation")
            .about("Read or change a physical Android device's own auto-rotate setting.")
            .discussion("The setting belongs to the device: the user, an app or another tool may have changed it. Turning a device with `trail rotate` locks its rotation, because the device would turn the interface back to its sensor within a moment; Trail gives the user's own setting back when the Session ends. `auto` hands the rotation back to the sensor now and settles that restoration; `lock` holds the interface at the rotation it has. Simulators, emulators and iPhones have no such setting: they fail capability_unavailable.")
            .subcommand(RotationStatusCommand::command())
            .subcommand(RotationAutoCommand::command())
            .subcommand(RotationLockCommand::command())
            .default_subcommand("status")
    }
}

arguments! {
    pub struct RotationStatusCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl RotationStatusCommand {
    pub fn command() -> Command {
        Command::new("status")
            .about("Show whether the device rotates automatically, who locked it and at which turn.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct RotationAutoCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl RotationAutoCommand {
    pub fn command() -> Command {
        Command::new("auto")
            .about("Turn auto-rotate on: the sensor decides the rotation again.")
            .discussion("If Trail had locked the rotation, this settles the restoration it owed: the device stays automatic when the Session ends.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct RotationLockCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl RotationLockCommand {
    pub fn command() -> Command {
        Command::new("lock")
            .about("Turn auto-rotate off: hold the interface at the rotation it has now.")
            .discussion("Trail saves the user's own setting first and gives it back when the Session ends (or on `trail rotation auto`). A device already locked is left as it is.")
            .parses::<Self>()
    }
}

/// Says the setting and who holds it: Trail's lock is undone with the Session (or `trail rotation
/// auto`); a lock the device already had is its user's.
pub(crate) fn rotation_lock_text(state: &DeviceRotationLockState) -> String {
    if state.automatic {
        return "Auto-rotate: on (the sensor decides)".to_owned();
    }
    let turns = state.locked_turns.map_or_else(
        || "unknown turn".to_owned(),
        |turns| format!("{turns} quarter turn{}", if turns == 1 { "" } else { "s" }),
    );
    let who = if state.changed_by_trail {
        "locked by Trail, restored when the Session ends or with `trail rotation auto`"
    } else {
        "locked on the device (not by Trail)"
    };
    format!("Auto-rotate: off, held at {turns}; {who}")
}

#[async_trait]
impl TrailRun for RotationStatusCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.device_rotation_lock(&selected).await?;
            let human = format!("Rotation of {}\n{}", result.device_id, rotation_lock_text(&result.state));
            output.success("rotation.status", &result, self.json, &human)
        }
        .await;
        output.finish("rotation.status", self.json, outcome)
    }
}

async fn change_rotation_lock(
    automatic: bool,
    device: Option<&str>,
    json: bool,
    environment: &dyn CommandEnvironment,
) -> Result<(), CommandFailure> {
    let command = if automatic { "rotation.auto" } else { "rotation.lock" };
    let output = TrailCommandOutput::new(environment);
    let outcome: Operation = async {
        let selected = select_device(device, environment)?;
        let result = environment.set_device_rotation_lock(&selected, automatic).await?;
        let headline = if automatic { "Auto-rotate on for" } else { "Auto-rotate off for" };
        let human = format!("{headline} {}\n{}", result.device_id, rotation_lock_text(&result.state));
        output.success(command, &result, json, &human)
    }
    .await;
    output.finish(command, json, outcome)
}

#[async_trait]
impl TrailRun for RotationAutoCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        change_rotation_lock(true, self.device.as_deref(), self.json, environment).await
    }
}

#[async_trait]
impl TrailRun for RotationLockCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        change_rotation_lock(false, self.device.as_deref(), self.json, environment).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_lock_the_device_already_had_is_not_blamed_on_trail() {
        let state =
            |automatic, locked_turns| DeviceRotationLockState { automatic, changed_by_trail: false, locked_turns };
        assert_eq!(
            rotation_lock_text(&state(false, Some(2))),
            "Auto-rotate: off, held at 2 quarter turns; locked on the device (not by Trail)"
        );
        assert_eq!(rotation_lock_text(&state(true, None)), "Auto-rotate: on (the sensor decides)");
    }
}
