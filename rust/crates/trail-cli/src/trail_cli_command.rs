use async_trait::async_trait;
use trail_args::{Arg, arguments};
use trail_client::installation::{
    TrailCommandLink, TrailCommandLinkError, TrailCommandLinkReport, TrailCommandLinkStatusState,
    TrailInstallationChannel, TrailProduct,
};
use trail_client::{TrailClientError, TrailClientErrorCode};

use crate::environment::CommandEnvironment;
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

fn report_lines(report: &TrailCommandLinkReport) -> Vec<String> {
    let location = report.location.clone().unwrap_or_else(|| {
        format!("unavailable (development build; set {})", TrailCommandLink::DIRECTORY_ENVIRONMENT_KEY)
    });
    let removed = report.target_exists == Some(false);
    let state = match report.state {
        TrailCommandLinkStatusState::Absent => "not installed",
        TrailCommandLinkStatusState::PointsHere => "installed, points to this Trail",
        TrailCommandLinkStatusState::PointsToAnotherTrail if removed => "points to a Trail that was removed",
        TrailCommandLinkStatusState::PointsToAnotherTrail => "points to another Trail",
        TrailCommandLinkStatusState::NotTrails => "not Trail's; left alone",
    };
    let mut lines = vec![format!("Link:    {location}"), format!("State:   {state}")];
    if let Some(target) = &report.target {
        let missing = if removed { " (missing)" } else { "" };
        lines.push(format!("Target:  {target}{missing}"));
    }
    if let Some(version) = &report.target_version {
        lines.push(format!("Version: {version}"));
    }
    let on_path = if report.directory_on_path { "is on PATH" } else { "is not on PATH" };
    lines.push(format!("PATH:    the link folder {on_path}"));
    if let Some(hint) = &report.path_hint {
        lines.push(format!("Add to your shell profile: {hint}"));
    }
    let found = report.first_on_path.clone().unwrap_or_else(|| format!("no {} on PATH", TrailProduct::COMMAND_NAME));
    lines.push(format!("Finds:   {found}"));
    if let Some(message) = &report.message {
        lines.push(message.clone());
    }
    lines
}

fn command_link_error(error: TrailCommandLinkError) -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::InvalidArgument, error.to_string())
}

/// Runs `change` on the link and reports it afterwards, with `message` for what was done.
fn run_link_command(
    command: &str,
    json: bool,
    message: Option<&str>,
    environment: &dyn CommandEnvironment,
    change: impl FnOnce(&TrailCommandLink) -> Result<(), TrailClientError>,
) -> Result<(), CommandFailure> {
    let output = TrailCommandOutput::new(environment);
    let link = environment.command_link();
    let outcome: Operation = change(&link).map_err(CommandError::from).and_then(|()| {
        let report = link.report(message);
        output.success(command, &report, json, &report_lines(&report).join("\n"))
    });
    output.finish(command, json, outcome)
}

#[async_trait]
impl TrailRun for CLIStatusCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_link_command("cli.status", self.json, None, environment, |_| Ok(()))
    }
}

#[async_trait]
impl TrailRun for CLIInstallCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let replace = self.replace;
        run_link_command("cli.install", self.json, Some("Linked."), environment, |link| {
            if TrailInstallationChannel::detect(link.executable.as_deref()) == TrailInstallationChannel::Homebrew {
                return Err(TrailClientError::new(
                    TrailClientErrorCode::InvalidArgument,
                    format!("Homebrew links {} itself; run `trail cli status` to see it.", TrailProduct::COMMAND_NAME),
                ));
            }
            link.install(replace).map(drop).map_err(command_link_error)
        })
    }
}

#[async_trait]
impl TrailRun for CLIRemoveCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_link_command("cli.remove", self.json, Some("Removed."), environment, |link| {
            link.remove().map(drop).map_err(command_link_error)
        })
    }
}
