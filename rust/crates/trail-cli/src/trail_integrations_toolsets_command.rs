use std::collections::BTreeSet;

use async_trait::async_trait;
use serde::Serialize;
use trail_args::{Arg, arguments};
use trail_client_models::{TrailToolset, TrailToolsetSettings};

use crate::environment::CommandEnvironment;
use crate::*;

/// `trail integrations toolsets`: which groups of tools the agent surface (MCP) offers. The same
/// document as Trail Desktop's Settings › Agents and the MCP's own toolset tools.
pub struct IntegrationsToolsetsCommand;

impl IntegrationsToolsetsCommand {
    pub fn command() -> Command {
        Command::new("toolsets")
            .about("Show or change which groups of tools agents get from the Trail MCP server.")
            .discussion("'basic' (the loop, devices and apps) is always on. The other groups are off until you enable them: 'trail integrations toolsets set --enable network --enable logs', or 'set --only network' to make that the whole list. The setting is the same for every agent and for Trail Desktop, and every session starts with it; an agent can turn on another group for its own session.")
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
        Command::new("get").about("List the toolsets and which ones are enabled.").parses::<Self>()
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

const TOOLSETS_RELOAD_NOTICE: &str =
    "Agents pick this up now in clients that reload the tool list (Claude Code); others on their next session.";

/// The CLI's one-line description (the MCP words its own).
fn summary(toolset: TrailToolset) -> &'static str {
    match toolset {
        TrailToolset::Basic => "The loop (snapshot, gestures, waits, screenshot), devices and apps. Always on.",
        TrailToolset::Device => {
            "Device management, wireless, fold/rotation, permissions, biometrics, region, app erase/export."
        }
        TrailToolset::Inspector => "Accessibility tree, app data, deep links, clipboard.",
        TrailToolset::ScreenReader => "Screen reader.",
        TrailToolset::LocationCamera => "Location, camera and microphone.",
        TrailToolset::Network => "Proxy, traffic, flows, conditions, React Native.",
        TrailToolset::Logs => "Logs, crashes, performance, state-change waits.",
        TrailToolset::Capture => "Video and capture library, scenarios.",
        TrailToolset::Advanced => "Daemon, doctor, diagnostics, stream, remote access, simulator services.",
    }
}

/// The validated request of `toolsets set`.
enum ToolsetsChange {
    Adjust { enable: BTreeSet<TrailToolset>, disable: BTreeSet<TrailToolset> },
    Only(BTreeSet<TrailToolset>),
}

impl ToolsetsChange {
    fn new(enable: &[String], disable: &[String], only: &[String]) -> Result<Self, CommandFailure> {
        let refused = |message: &str| Err(CommandFailure::Usage(message.to_owned()));
        let changes_some = !enable.is_empty() || !disable.is_empty();
        if !only.is_empty() && changes_some {
            return refused("--only cannot be combined with --enable or --disable.");
        }
        if only.is_empty() && !changes_some {
            return refused("Name what to change: --enable <id>, --disable <id> or --only <id>.");
        }
        if !only.is_empty() {
            return Ok(Self::Only(parse_toolsets(only)?));
        }
        let enable = parse_toolsets(enable)?;
        let disable = parse_toolsets(disable)?;
        if disable.contains(&TrailToolset::Basic) {
            return refused("'basic' is always on and cannot be disabled.");
        }
        if let Some(both) = enable.intersection(&disable).map(|toolset| toolset.as_str()).min() {
            return refused(&format!("'{both}' is in both --enable and --disable."));
        }
        Ok(Self::Adjust { enable, disable })
    }

    fn apply(&self, current: &BTreeSet<TrailToolset>) -> BTreeSet<TrailToolset> {
        let mut result = match self {
            Self::Only(ids) => ids.clone(),
            Self::Adjust { enable, disable } => {
                current.union(enable).filter(|toolset| !disable.contains(toolset)).copied().collect()
            }
        };
        result.insert(TrailToolset::Basic);
        result
    }
}

fn parse_toolsets(ids: &[String]) -> Result<BTreeSet<TrailToolset>, CommandFailure> {
    ids.iter()
        .map(|id| {
            TrailToolset::from_raw(id).ok_or_else(|| {
                let known: Vec<&str> = TrailToolset::ALL.iter().map(TrailToolset::as_str).collect();
                CommandFailure::Usage(format!("Unknown toolset '{id}'. Toolsets: {}.", known.join(", ")))
            })
        })
        .collect()
}

#[derive(Serialize)]
struct ToolsetEntry {
    id: &'static str,
    enabled: bool,
    fixed: bool,
    summary: &'static str,
}

#[derive(Serialize)]
struct ToolsetsReport {
    toolsets: Vec<ToolsetEntry>,
}

impl ToolsetsReport {
    fn new(settings: &TrailToolsetSettings) -> Self {
        let toolsets = TrailToolset::ALL
            .iter()
            .map(|toolset| ToolsetEntry {
                id: toolset.as_str(),
                enabled: settings.enabled.contains(toolset),
                fixed: *toolset == TrailToolset::Basic,
                summary: summary(*toolset),
            })
            .collect();
        Self { toolsets }
    }
}

fn toolsets_lines(settings: &TrailToolsetSettings) -> Vec<String> {
    let width = TrailToolset::ALL.iter().map(|toolset| toolset.as_str().len()).max().unwrap_or(0);
    TrailToolset::ALL
        .iter()
        .map(|toolset| {
            let mark = if settings.enabled.contains(toolset) { "\u{2713}" } else { "\u{2013}" };
            format!("{mark}  {:<width$}  {}", toolset.as_str(), summary(*toolset))
        })
        .collect()
}

#[async_trait]
impl TrailRun for IntegrationsToolsetsGetCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "integrations.toolsets.get";
        let printer = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let settings = environment.toolsets().await?;
            let report = ToolsetsReport::new(&settings);
            printer.success(COMMAND, &report, self.json, &toolsets_lines(&settings).join("\n"))
        }
        .await;
        printer.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for IntegrationsToolsetsSetCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "integrations.toolsets.set";
        let change = ToolsetsChange::new(&self.enable, &self.disable, &self.only)?;
        let printer = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let current = environment.toolsets().await?;
            let settings = environment.set_toolsets(change.apply(&current.enabled)).await?;
            let mut lines = toolsets_lines(&settings);
            lines.extend([String::new(), TOOLSETS_RELOAD_NOTICE.to_owned()]);
            printer.success(COMMAND, &ToolsetsReport::new(&settings), self.json, &lines.join("\n"))
        }
        .await;
        printer.finish(COMMAND, self.json, outcome)
    }
}
