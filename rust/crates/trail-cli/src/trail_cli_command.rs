use async_trait::async_trait;
use trail_args::{Arg, arguments};
use trail_client::installation::{
    TrailCommandLink, TrailCommandLinkAction, TrailCommandLinkError, TrailCommandLinkReport,
    TrailCommandLinkStatusState, TrailProduct,
};
use trail_client::{TrailClientError, TrailClientErrorCode};

use crate::environment::CommandEnvironment;
use crate::*;

/// The managed `trail` command in the user's terminal.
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

/// PATH and the installations belong to this process, even when a different copy started the daemon.
pub(crate) fn installation_lines(report: &TrailCommandLinkReport) -> Vec<String> {
    let found = report.first_on_path.clone().unwrap_or_else(|| format!("no {} on PATH", TrailProduct::COMMAND_NAME));
    let mut lines = vec![format!("Finds:   {}", found.replace(char::is_control, "�"))];
    if !report.inventory.installations.is_empty() {
        lines.push("Installations:".to_owned());
    }
    for copy in &report.inventory.installations {
        let name = match copy.source.as_str() {
            "app" => "Trail Desktop",
            "homebrew" => "Homebrew",
            "native" => "Native installer",
            _ => "Standalone",
        };
        let version = copy.version.as_ref().map(|value| format!(" {value}")).unwrap_or_default();
        let role = match (copy.current, copy.first_on_path) {
            (true, true) => " (current, first on PATH)",
            (true, false) => " (current)",
            (false, true) => " (first on PATH)",
            (false, false) => "",
        };
        let components = match (copy.cli_requested, copy.desktop_requested) {
            (Some(true), Some(true)) => " [CLI and Trail Desktop]",
            (Some(true), Some(false)) => " [CLI]",
            (Some(false), Some(true)) => " [Trail Desktop]",
            _ => "",
        };
        let command = copy.launcher.as_ref().unwrap_or(&copy.command);
        lines.push(format!("  {name}{version}{components}{role}  {command}").replace(char::is_control, "�"));
    }
    lines.extend(report.inventory.warnings.iter().map(|warning| format!("Warning: {warning}")));
    lines
}

fn report_lines(report: &TrailCommandLinkReport) -> Vec<String> {
    let location = report.location.clone().unwrap_or_else(|| {
        format!("unavailable (development build; set {})", TrailCommandLink::DIRECTORY_ENVIRONMENT_KEY)
    });
    let removed = report.target_exists == Some(false);
    let state = match report.state {
        TrailCommandLinkStatusState::Absent if report.first_on_path.is_some() => "no managed command",
        TrailCommandLinkStatusState::Absent => "not installed",
        TrailCommandLinkStatusState::PointsHere => "installed, points to this Trail",
        TrailCommandLinkStatusState::PointsToAnotherTrail if removed => "points to a Trail that was removed",
        TrailCommandLinkStatusState::PointsToAnotherTrail => "points to another Trail",
        TrailCommandLinkStatusState::NotTrails => "not Trail's; left alone",
    };
    let label = if cfg!(windows) { "Command: " } else { "Link:    " };
    let mut lines = vec![format!("{label}{location}"), format!("State:   {state}")];
    if let Some(target) = &report.target {
        let missing = if removed { " (missing)" } else { "" };
        lines.push(format!("Target:  {target}{missing}"));
    }
    if let Some(version) = &report.target_version {
        lines.push(format!("Version: {version}"));
    }
    let on_path = if report.directory_on_path { "is on PATH" } else { "is not on PATH" };
    lines.push(format!("PATH:    the command folder {on_path}"));
    if let Some(hint) = &report.path_hint {
        lines.push(format!("Add to your shell profile: {hint}"));
    }
    lines.extend(installation_lines(report));
    if let Some(message) = &report.message {
        lines.push(message.clone());
    }
    lines.into_iter().map(|line| line.replace(char::is_control, "�")).collect()
}

fn command_link_error(error: TrailCommandLinkError) -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::InvalidArgument, error.to_string())
}

/// A terminal and an MCP client perform the same changes and report the same facts.
fn run_link_command(
    command: &str,
    json: bool,
    action: Option<TrailCommandLinkAction>,
    environment: &dyn CommandEnvironment,
) -> Result<(), CommandFailure> {
    let output = TrailCommandOutput::new(environment);
    let link = environment.command_link();
    let result = match action {
        Some(action) => link.perform(action),
        None => Ok(link.report(None)),
    };
    let outcome: Operation = result
        .map_err(command_link_error)
        .map_err(CommandError::from)
        .and_then(|report| output.success(command, &report, json, &report_lines(&report).join("\n")));
    output.finish(command, json, outcome)
}

#[async_trait]
impl TrailRun for CLIStatusCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_link_command("cli.status", self.json, None, environment)
    }
}

#[async_trait]
impl TrailRun for CLIInstallCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let action = if self.replace { TrailCommandLinkAction::Replace } else { TrailCommandLinkAction::Install };
        run_link_command("cli.install", self.json, Some(action), environment)
    }
}

#[async_trait]
impl TrailRun for CLIRemoveCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_link_command("cli.remove", self.json, Some(TrailCommandLinkAction::Remove), environment)
    }
}
