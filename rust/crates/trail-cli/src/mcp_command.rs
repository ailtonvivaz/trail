use trail_args::{Arg, Parsing, arguments};

use crate::*;

pub struct MCPCommand;

impl MCPCommand {
    pub fn command() -> Command {
        Command::new("mcp")
            .about("Run the Trail MCP server, or inspect its tool catalog.")
            .subcommand(MCPCommandServe::command())
            .subcommand(MCPCommandCatalog::command())
            .default_subcommand("serve")
    }
}

arguments! {
    pub struct MCPCommandSelection {
        toolset_names: Vec<String> = Arg::option().long("toolset").parsing(Parsing::UpToNextOption).help("Pin the MCP toolsets to expose (basic is always on; `all` exposes every tool). Repeat for more. Without it the saved toolsets are used (`trail integrations toolsets get`)."),
        tool_names: Vec<String> = Arg::option().long("tool").parsing(Parsing::UpToNextOption).help("Also expose an exact MCP tool name. Repeat for more tools."),
    }
}

arguments! {
    pub struct MCPCommandServe {
        selection: MCPCommandSelection,
        maximum_concurrent_calls: i64 = Arg::option().long("max-concurrent-calls").help("Maximum active MCP tool calls before excess calls fail immediately.").default_value("8"),
    }
}

impl MCPCommandServe {
    pub fn command() -> Command {
        Command::new("serve")
            .about("Run the Trail MCP server over standard input and output (the default).")
            .parses::<Self>()
    }
}

arguments! {
    pub struct MCPCommandCatalog {
        selection: MCPCommandSelection,
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl MCPCommandCatalog {
    pub fn command() -> Command {
        Command::new("catalog")
            .about("Measure the tools the MCP server publishes, in bytes, without a daemon.")
            .parses::<Self>()
    }
}

