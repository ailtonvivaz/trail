use trail_args::{Arg, arguments};

use crate::*;

/// `trail integrations toolsets`: which groups of tools the agent surface (MCP) offers. The same
/// document as Trail Desktop's Settings › Agents and the MCP's own toolset tools.
pub struct IntegrationsToolsetsCommand;

impl IntegrationsToolsetsCommand {
    pub fn command() -> Command {
        Command::new("toolsets")
            .about("Show or change which groups of tools agents get from the Trail MCP server.")
            .discussion("'basic' (the loop, devices and apps) is always on. The other groups are off until you enable them: 'trail integrations toolsets set --enable network --enable logs', or 'set --only network' to make that the whole list. The setting is the same for every agent and for Trail Desktop.")
            .subcommand(IntegrationsToolsetsGetCommand::command())
            .subcommand(IntegrationsToolsetsSetCommand::command())
            .default_subcommand("get")
    }
}

arguments! {
    pub struct IntegrationsToolsetsGetCommand {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl IntegrationsToolsetsGetCommand {
    pub fn command() -> Command {
        Command::new("get")
            .about("List the toolsets and which ones are enabled.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct IntegrationsToolsetsSetCommand {
        enable: Vec<String> = Arg::option().help("Toolset to turn on. Repeatable."),
        disable: Vec<String> = Arg::option().help("Toolset to turn off. Repeatable."),
        only: Vec<String> = Arg::option().help("Make exactly these toolsets (plus basic) the enabled ones. Repeatable."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl IntegrationsToolsetsSetCommand {
    pub fn command() -> Command {
        Command::new("set")
            .about("Enable or disable toolsets (basic is always on).")
            .discussion("--enable and --disable change only the toolsets they name and can be repeated. --only replaces the whole list (plus basic) and cannot be combined with them. Toolsets: basic, device, inspector, screen-reader, location-camera, network, logs, capture, advanced.")
            .parses::<Self>()
    }
}

