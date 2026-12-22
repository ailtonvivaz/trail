use async_trait::async_trait;
use trail_args::{Arg, Parsing, arguments};
use trail_client::{ClientIdentityDetector, TrailClient, TrailClientConfiguration};
use trail_mcp::{TrailMcpCatalogReport, TrailMcpToolSelection, service};

use crate::environment::CommandEnvironment;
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

impl MCPCommandSelection {
    fn resolve(&self) -> Result<TrailMcpToolSelection, CommandFailure> {
        TrailMcpToolSelection::from_names(&self.toolset_names, self.tool_names.clone())
            .map_err(|error| CommandFailure::Usage(error.to_string()))
    }
}

/// Reports a failure that stops the server before it serves.
fn refused_to_serve(environment: &dyn CommandEnvironment, reason: &str) -> CommandFailure {
    environment.write_standard_error(&format!("Error: {reason}\n"));
    CommandFailure::FAILED
}

#[async_trait]
impl TrailRun for MCPCommandServe {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let maximum = usize::try_from(self.maximum_concurrent_calls)
            .ok()
            .filter(|maximum| *maximum > 0)
            .ok_or_else(|| CommandFailure::Usage("--max-concurrent-calls must be greater than zero.".to_owned()))?;
        let selection = self.selection.resolve()?;
        let variable = |name: &str| std::env::var(name).ok();
        let home = trail_host::paths::user_home().unwrap_or_default();
        let configuration = TrailClientConfiguration::development_default(&variable, &home);
        let identity = ClientIdentityDetector::mcp();
        // Constructing the client starts nothing: the daemon starts inside the first tool call.
        let client = TrailClient::new(configuration, identity.kind, identity.instance_id);
        // A selection naming a tool the catalog does not have stops here, before serving.
        let server = service::server(client, variable("TRAIL_DEVICE"), selection, maximum)
            .map_err(|error| refused_to_serve(environment, &error.to_string()))?;
        if let Err(error) = service::run_stdio(server).await {
            return Err(refused_to_serve(environment, &error.to_string()));
        }
        Ok(())
    }
}

fn catalog_text(report: &TrailMcpCatalogReport) -> String {
    let header = ["tool", "visible", "description", "input", "output", "wire", "alwaysLoad"].join("\t");
    let mut tools: Vec<_> = report.tools.iter().collect();
    tools.sort_by(|left, right| right.visible_bytes.cmp(&left.visible_bytes).then_with(|| left.name.cmp(&right.name)));
    let mut lines = vec![header];
    lines.extend(tools.iter().map(|tool| {
        format!(
            "{}\t{}\t{}\t{}\t{}\t{}\t{}",
            tool.name,
            tool.visible_bytes,
            tool.description_bytes,
            tool.input_schema_bytes,
            tool.output_schema_bytes,
            tool.wire_bytes,
            if tool.always_load { "yes" } else { "-" }
        )
    }));
    lines.extend([
        String::new(),
        format!("tools: {}", report.tool_count),
        format!("visible to the model: {} bytes", report.visible_bytes),
        format!("output schemas (not shown to the model by Claude Code): {} bytes", report.output_schema_bytes),
        format!("wire (tools/list): {} bytes", report.wire_bytes),
        format!("alwaysLoad: {} tools, {} bytes visible", report.always_load_count, report.always_load_visible_bytes),
        format!("deferred names (Claude Code lists only these): {} bytes", report.deferred_name_bytes),
        format!("instructions: {} bytes", report.instructions_bytes),
    ]);
    if let Some(largest) = &report.largest_visible_tool {
        lines.push(format!("largest visible tool: {} ({} bytes)", largest.name, largest.visible_bytes));
    }
    lines.join("\n")
}

#[async_trait]
impl TrailRun for MCPCommandCatalog {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "mcp.catalog";
        let selection = self.selection.resolve()?;
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let report = TrailMcpCatalogReport::make(&selection).map_err(CommandError::unexpected)?;
            output.success(COMMAND, &report, self.json, &catalog_text(&report))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}
