use trail_args::{Arg, arguments};

use crate::*;

/// `trail remote …`: Trail Remote's access to this Mac, the same actions as the Desktop's
/// Settings and the MCP tool (`TrailRemoteAccessAction`).
pub struct RemoteCommand;

impl RemoteCommand {
    pub fn command() -> Command {
        Command::new("remote")
            .about("Let a paired iPhone or iPad use this Mac's devices over the local network.")
            .subcommand(RemoteStatusCommand::command())
            .subcommand(RemoteEnableCommand::command())
            .subcommand(RemoteDisableCommand::command())
            .subcommand(RemotePairCommand::command())
            .subcommand(RemoteResumeCommand::command())
            .subcommand(RemoteAllowCommand::command())
            .subcommand(RemoteRefuseCommand::command())
            .subcommand(RemoteRevokeCommand::command())
            .default_subcommand("status")
    }
}

arguments! {
    pub struct RemoteStatusCommand {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl RemoteStatusCommand {
    pub fn command() -> Command {
        Command::new("status")
            .about("Whether remote access is on, this Mac's addresses, paired devices and devices waiting.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct RemoteEnableCommand {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl RemoteEnableCommand {
    pub fn command() -> Command {
        Command::new("enable")
            .about("Turn remote access on: a TLS listener on the local network, for paired devices only.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct RemoteDisableCommand {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl RemoteDisableCommand {
    pub fn command() -> Command {
        Command::new("disable")
            .about("Turn remote access off and close every remote connection.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct RemotePairCommand {
        json: bool = Arg::flag().help("Emit one stable JSON result envelope (it includes the one-time pairing URL)."),
    }
}

impl RemotePairCommand {
    pub fn command() -> Command {
        Command::new("pair")
            .about("Show a pairing link and QR to scan with Trail on the iPhone or iPad; it works once, for two minutes.")
            .discussion("The link holds a secret: use it only on the device you mean to pair. The Mac still asks to allow the device: read the code it shows, then run `trail remote allow <request> --code <code>`.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct RemoteAllowCommand {
        request: String = Arg::argument().help("Request ID, as `trail remote status` prints it."),
        code: Option<String> = Arg::option().help("The six digits shown on the iPhone or iPad (a wrong code leaves it waiting)."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl RemoteAllowCommand {
    pub fn command() -> Command {
        Command::new("allow")
            .about("Allow a device waiting to pair, with the six-digit code it shows.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct RemoteResumeCommand {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl RemoteResumeCommand {
    pub fn command() -> Command {
        Command::new("resume")
            .about("Accept nearby pairing again after three refused or expired requests paused it.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct RemoteRefuseCommand {
        request: String = Arg::argument().help("Request ID, as `trail remote status` prints it."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl RemoteRefuseCommand {
    pub fn command() -> Command {
        Command::new("refuse")
            .about("Refuse a device waiting to pair.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct RemoteRevokeCommand {
        client: String = Arg::argument().help("Client ID, as `trail remote status` prints it."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl RemoteRevokeCommand {
    pub fn command() -> Command {
        Command::new("revoke")
            .about("Forget a paired device and close its connections; it must pair again.")
            .parses::<Self>()
    }
}

