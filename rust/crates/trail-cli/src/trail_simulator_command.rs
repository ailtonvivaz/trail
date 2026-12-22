use trail_args::{Arg, arguments};

use crate::*;

pub struct SimulatorCommand;

impl SimulatorCommand {
    pub fn command() -> Command {
        Command::new("simulator")
            .about("See and change how Trail runs iOS Simulators.")
            .subcommand(ServicesCommand::command())
            .subcommand(SlimNowCommand::command())
            .subcommand(MeasureCommand::command())
    }
}

pub struct ServicesCommand;

impl ServicesCommand {
    pub fn command() -> Command {
        Command::new("services")
            .about("The system services Trail turns off in a Simulator, and who turned what on.")
            .subcommand(ServicesListCommand::command())
            .subcommand(ServicesEnableCommand::command())
            .subcommand(ServicesDisableCommand::command())
            .subcommand(ServicesResetCommand::command())
            .subcommand(ServicesOnCommand::command())
            .subcommand(ServicesOffCommand::command())
            .subcommand(ServicesClearWidgetsCommand::command())
            .subcommand(ServicesRestoreHomeCommand::command())
            .subcommand(ServicesCancelHomeCommand::command())
    }
}

arguments! {
    pub struct ServicesListCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: Option<String> = Arg::option().help("Bundle ID of an installed app: group the services by what it declares."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ServicesListCommand {
    pub fn command() -> Command {
        Command::new("list")
            .about("What is on and off, what a device is actually running, and what is waiting for an answer.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ServicesEnableCommand {
        feature: Option<String> = Arg::argument().help("Feature identifier, as `simulator services list` prints it."),
        all: bool = Arg::flag().help("Every service in the list at once."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        reason: String = Arg::option().help("What made you turn it on; it is kept with the choice.").default_value("user"),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ServicesEnableCommand {
    pub fn command() -> Command {
        Command::new("enable")
            .about("Turn a service on, or every one with --all, and keep it on for this device.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ServicesDisableCommand {
        feature: Option<String> = Arg::argument().help("Feature identifier, as `simulator services list` prints it."),
        all: bool = Arg::flag().help("Every service in the list at once."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        reason: String = Arg::option().help("What made you turn it off; it is kept with the choice.").default_value("user"),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ServicesDisableCommand {
    pub fn command() -> Command {
        Command::new("disable")
            .about("Turn a service off, or every one with --all, and keep it off for this device.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ServicesResetCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ServicesResetCommand {
    pub fn command() -> Command {
        Command::new("reset")
            .about("Load every service back now, and forget this device's own choices.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ServicesOnCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ServicesOnCommand {
    pub fn command() -> Command {
        Command::new("on")
            .about("Let Trail turn services off from now on, for one device or for all of them.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ServicesOffCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ServicesOffCommand {
    pub fn command() -> Command {
        Command::new("off")
            .about("Leave Simulators exactly as Apple ships them.")
            .parses::<Self>()
    }
}

arguments! {
    /// Apple's widgets on the home screen keep their own processes running. Clearing them edits the
    /// person's layout, so Trail only offers it; it lands at the next boot Trail does.
    pub struct ServicesClearWidgetsCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ServicesClearWidgetsCommand {
    pub fn command() -> Command {
        Command::new("clear-widgets")
            .about("Take Apple's widgets off a Simulator's home screen at its next boot, keeping a copy.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ServicesRestoreHomeCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ServicesRestoreHomeCommand {
    pub fn command() -> Command {
        Command::new("restore-home")
            .about("Put back a Simulator's home screen from before its widgets were cleared, at its next boot.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ServicesCancelHomeCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ServicesCancelHomeCommand {
    pub fn command() -> Command {
        Command::new("cancel-home")
            .about("Take back a home screen change that is still waiting for the next boot.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct SlimNowCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl SlimNowCommand {
    pub fn command() -> Command {
        Command::new("slim-now")
            .about("Unload the profile's services in a Simulator that is already running, writing nothing to it.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct MeasureCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        top: i64 = Arg::option().help("How many of the heaviest processes to name.").default_value("0"),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl MeasureCommand {
    pub fn command() -> Command {
        Command::new("measure")
            .about("What a booted Simulator costs the host right now.")
            .parses::<Self>()
    }
}

