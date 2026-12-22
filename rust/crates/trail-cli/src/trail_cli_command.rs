use trail_args::{Arg, arguments};

use crate::*;

/// The managed `trail` command in the user's terminal: a link in `~/.local/bin` to this installation.
pub struct CLICommand;

impl CLICommand {
    pub fn command() -> Command {
        Command::new("cli")
            .about("Show, install or remove the terminal command link to this Trail.")
            .discussion("`install` links this installation into ~/.local/bin so a terminal finds it. It never runs on its own, never edits shell profiles and never touches a file or link that is not Trail's. A link whose Trail was removed is repaired the next time a Trail release starts.")
            .subcommand(CLIStatusCommand::command())
            .subcommand(CLIInstallCommand::command())
            .subcommand(CLIRemoveCommand::command())
            .default_subcommand("status")
    }
}

arguments! {
    pub struct CLIStatusCommand {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CLIStatusCommand {
    pub fn command() -> Command {
        Command::new("status")
            .about("Show where the terminal command link points and whether a terminal finds it.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CLIInstallCommand {
        replace: bool = Arg::flag().help("Point the link here when it points to another Trail that still exists."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CLIInstallCommand {
    pub fn command() -> Command {
        Command::new("install")
            .about("Link this Trail into ~/.local/bin so a terminal finds it.")
            .discussion("Refuses an app that has not been moved to Applications, a Homebrew install (brew links its own) and anything that is not Trail's.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CLIRemoveCommand {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CLIRemoveCommand {
    pub fn command() -> Command {
        Command::new("remove")
            .about("Remove the terminal command link when it points to this Trail or is broken.")
            .parses::<Self>()
    }
}

