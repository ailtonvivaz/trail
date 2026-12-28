use async_trait::async_trait;
use serde::Serialize;
use trail_args::{Arg, arguments};
use trail_base::THIS_HOST;
use trail_base::TrailErrorDetail;
use trail_client::installation::TrailInstallationChannel;
use trail_client::{TrailClientError, TrailClientErrorCode};

use crate::environment::CommandEnvironment;
use crate::*;

arguments! {
    /// `trail update`: says whether a newer Trail exists and, with `--confirm`, has the app install it.
    pub struct UpdateCommand {
        confirm: bool = Arg::flag().help("Update this Trail when it is an app installation and a newer release exists."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl UpdateCommand {
    pub fn command() -> Command {
        Command::new("update")
            .about("Check for a newer Trail and, with --confirm, update this installation.")
            .discussion("With no option, prints the installed version, the latest release, how this Trail was installed and what to do; it changes nothing. --confirm updates an app installation: Trail Desktop installs the release and relaunches itself. A Homebrew or standalone installation only prints its own update instruction; Trail never runs it for you.")
            .parses::<Self>()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum TrailUpdateAction {
    /// Up to date, or nothing was asked.
    None,
    /// The app was asked to install; it relaunches when done.
    Requested,
    /// This channel updates by its own instruction.
    Manual,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct TrailUpdateReport {
    pub installed: String,
    pub latest: String,
    pub update_available: bool,
    /// A newer release exists but needs a newer macOS than this Mac runs.
    pub requires_newer_system: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub minimum_system_version: Option<String>,
    pub channel: String,
    pub action: TrailUpdateAction,
    #[serde(rename = "downloadURL")]
    pub download_url: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub instruction: Option<String>,
    pub message: String,
}

impl TrailUpdateReport {
    fn human_lines(&self) -> Vec<String> {
        let mut lines = vec![
            format!("Installed: {}", self.installed),
            format!("Latest:    {}", self.latest),
            format!("Channel:   {}", self.channel),
            self.message.clone(),
        ];
        if let Some(instruction) = &self.instruction
            && self.action != TrailUpdateAction::Requested
        {
            lines.push(instruction.clone());
        }
        lines
    }
}

pub(crate) async fn update_report(environment: &dyn CommandEnvironment, confirm: bool) -> Operation<TrailUpdateReport> {
    let status = environment.update().check_for_update().await?;
    let executable = environment.command_link().executable;
    let channel = TrailInstallationChannel::detect(executable.as_deref());
    let instruction = channel.update_instruction(executable.as_deref());
    let latest = status.latest.as_str().to_owned();
    // The shared release feed describes a Mac app. Its enclosure is never a package
    // for another installer. Link to the selected tag without promising a specific asset.
    let download_url = match channel {
        TrailInstallationChannel::App => status.download_url.clone(),
        TrailInstallationChannel::Homebrew | TrailInstallationChannel::Standalone => {
            format!("{}/tag/v{latest}", TrailInstallationChannel::RELEASES_URL)
        }
    };

    let report = |action: TrailUpdateAction, message: String, instruction: Option<String>| TrailUpdateReport {
        installed: status.installed.as_str().to_owned(),
        latest: latest.clone(),
        update_available: status.is_update_available,
        requires_newer_system: status.requires_newer_system,
        minimum_system_version: if channel == TrailInstallationChannel::Standalone {
            None
        } else {
            status.minimum_system_version.clone()
        },
        channel: channel.as_str().to_owned(),
        action,
        download_url: download_url.clone(),
        instruction,
        message,
    };

    if status.requires_newer_system {
        let system = status
            .minimum_system_version
            .as_ref()
            .map_or_else(|| "a newer macOS".to_owned(), |version| format!("macOS {version}"));
        let message = format!("Trail {latest} needs {system}; {THIS_HOST} cannot install it.");
        return Ok(report(TrailUpdateAction::None, message, None));
    }
    if !status.is_update_available {
        return Ok(report(TrailUpdateAction::None, "Trail is up to date.".to_owned(), None));
    }
    match channel {
        TrailInstallationChannel::App => {
            if !confirm {
                let message = format!("Trail {latest} is available. Run `trail update --confirm` to install it.");
                return Ok(report(TrailUpdateAction::None, message, None));
            }
            let Some(bundle) = TrailInstallationChannel::app_bundle(executable.as_deref()) else {
                let mut error = TrailClientError::new(
                    TrailClientErrorCode::CapabilityUnavailable,
                    "The Trail app that holds this command could not be located.",
                );
                error.details = vec![TrailErrorDetail::new("remediation", instruction)];
                return Err(error.into());
            };
            environment.update().request_install(&bundle)?;
            let message = format!("Asked Trail to install {latest}. It relaunches when the update is ready.");
            Ok(report(TrailUpdateAction::Requested, message, None))
        }
        // Never executes: a package manager or a download is the person's to run.
        TrailInstallationChannel::Homebrew | TrailInstallationChannel::Standalone => {
            let message = format!("Trail {latest} is available.");
            Ok(report(TrailUpdateAction::Manual, message, Some(instruction)))
        }
    }
}

#[async_trait]
impl TrailRun for UpdateCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "update";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let report = update_report(environment, self.confirm).await?;
            output.success(COMMAND, &report, self.json, &report.human_lines().join("\n"))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}
