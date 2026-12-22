use trail_args::{Arg, arguments};

use crate::*;

/// Puts Trail in the user's coding agents: the Trail skills in their skills folder and the Trail
/// MCP server in their configuration.
pub struct IntegrationsCommand;

impl IntegrationsCommand {
    pub fn command() -> Command {
        Command::new("integrations")
            .about("Install Trail skills and register the Trail MCP server in Claude Code and Codex.")
            .subcommand(IntegrationsStatusCommand::command())
            .subcommand(IntegrationsInstallSkillCommand::command())
            .subcommand(IntegrationsConnectCommand::command())
            .subcommand(IntegrationsToolsetsCommand::command())
            .default_subcommand("status")
    }
}

pub struct IntegrationsStatusCommand;

impl IntegrationsStatusCommand {
    pub fn command() -> Command {
        Command::new("status")
            .about("Show whether each agent is detected and whether the Trail skills and MCP server are in it.")
    }
}

arguments! {
    pub struct IntegrationsInstallSkillCommand {
        agent: String = Arg::argument().help("claude-code, codex, or all."),
        remove: bool = Arg::flag().help("Remove the Trail skills."),
        force: bool = Arg::flag().help("Replace a skill folder or link Trail didn't create. It is deleted, with no backup."),
    }
}

impl IntegrationsInstallSkillCommand {
    pub fn command() -> Command {
        Command::new("install-skill")
            .about("Install or update Trail skills for Claude Code, Codex, or both. Trail's own skills are replaced in place.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct IntegrationsConnectCommand {
        agent: String = Arg::argument().help("claude-code, codex, or all."),
        remove: bool = Arg::flag().help("Unregister Trail's MCP server instead."),
    }
}

impl IntegrationsConnectCommand {
    pub fn command() -> Command {
        Command::new("connect")
            .about("Register this Trail's MCP server in an agent (claude-code, codex, or all) through its CLI.")
            .parses::<Self>()
    }
}

