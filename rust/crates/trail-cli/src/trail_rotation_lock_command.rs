use trail_args::{Arg, arguments};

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

