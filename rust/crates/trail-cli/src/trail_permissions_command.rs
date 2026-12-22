use trail_args::{Arg, arguments};

use crate::*;

pub struct PermissionsCommand;

impl PermissionsCommand {
    pub fn command() -> Command {
        Command::new("permissions")
            .about("Inspect or change application permissions on one device.")
            .subcommand(PermissionsCommandList::command())
            .subcommand(PermissionsCommandSet::command())
            .subcommand(PermissionsCommandReset::command())
    }
}

arguments! {
    pub struct PermissionsCommandList {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: String = Arg::option().help(help::APPLICATION_BUNDLE_IDENTIFIER),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl PermissionsCommandList {
    pub fn command() -> Command {
        Command::new("list")
            .about("List declared permissions and current states.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct PermissionsCommandSet {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: String = Arg::option().help(help::APPLICATION_BUNDLE_IDENTIFIER),
        kind: String = Arg::option().help("Canonical permission kind."),
        status: String = Arg::option().help("Canonical target status."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl PermissionsCommandSet {
    pub fn command() -> Command {
        Command::new("set")
            .about("Apply and confirm one application permission state.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct PermissionsCommandReset {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: String = Arg::option().help(help::APPLICATION_BUNDLE_IDENTIFIER),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl PermissionsCommandReset {
    pub fn command() -> Command {
        Command::new("reset")
            .about("Reset all application permissions to Ask.")
            .parses::<Self>()
    }
}

