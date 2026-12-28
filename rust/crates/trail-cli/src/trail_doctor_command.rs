use std::path::Path;
use trail_base::this_host;

use async_trait::async_trait;
use serde::Serialize;
use trail_args::{Arg, arg_enum, arguments};
use trail_client::installation::{TrailCommandLinkReport, current_executable, resolve_daemon_executable};
use trail_client::{TrailCallConfirmation, modeled_error};
use trail_client_models::{
    HostReadinessReport, HostReadinessStatus, ObservationPollException, TrailPlatformSetupSnapshot,
    TrailPlatformSetupUnavailable,
};
use trail_logging::{Area, LogValue, Logger};
use trail_mcp::human_input::ADB_SERVER_RESTART_WARNING;

use crate::environment::CommandEnvironment;
use crate::trail_cli_command::installation_lines;
use crate::trail_setup_formatting as setup_text;
use crate::*;

static LOG: Logger = Logger::new(Area::Cli, "doctor");

arg_enum! {
    pub enum DoctorFix {
        AdbServer = "adb-server",
    }
}

arguments! {
    pub struct DoctorCommand {
        json: bool = Arg::flag().help(help::JSON),
        fix: Option<DoctorFix> = Arg::option().help("Fix a problem the doctor reported before checking again. The only fix is adb-server: restart the adb server."),
        confirmation: TrailConfirmationOptions,
    }
}

impl DoctorCommand {
    pub fn command() -> Command {
        Command::new("doctor")
            .about(concat!("Check whether ", this_host!(), " can run Trail's iOS and Android platforms."))
            .discussion("Read-only: runs the daemon's bounded readiness probes (starting the daemon when none is running) and never boots a device. One ready platform is enough. Exits non-zero when no platform can run Trail.")
            .parses::<Self>()
    }
}

/// The readiness report with the platform setup state beside it (`setup`, the `platformSetup`
/// topic's document); every readiness field keeps its place.
#[derive(Serialize)]
struct DoctorPayload<'a> {
    #[serde(flatten)]
    report: &'a HostReadinessReport,
    #[serde(rename = "commandLink")]
    command_link: &'a TrailCommandLinkReport,
    #[serde(skip_serializing_if = "Option::is_none")]
    setup: Option<&'a TrailPlatformSetupSnapshot>,
    /// Why `setup` is missing, when the setup state could not be read.
    #[serde(rename = "setupUnavailable", skip_serializing_if = "Option::is_none")]
    setup_unavailable: Option<&'a TrailPlatformSetupUnavailable>,
}

/// Applies a fix with the person's `--confirm`. Without it nothing runs and the command stops
/// with the warning.
async fn apply(fix: DoctorFix, confirmed: bool, environment: &dyn CommandEnvironment, json: bool) -> Operation {
    match fix {
        DoctorFix::AdbServer => {
            if !confirmed {
                return Err(confirmation_required(
                    "Restarting the adb server needs your confirmation.",
                    "adb.server.restart",
                    ADB_SERVER_RESTART_WARNING,
                )
                .into());
            }
            // The person's `--confirm` is the confirmation the daemon asks for as well.
            with_progress(
                environment,
                json,
                "Restarting the adb server…",
                TrailCallConfirmation::confirmed(true, environment.pairing().restart_adb_server()),
            )
            .await?;
            Ok(())
        }
    }
}

/// The platform lines `trail daemon status` also prints, then the one answer the person came for.
pub(crate) fn doctor_lines(report: &HostReadinessReport) -> Vec<String> {
    let ready: Vec<String> = report
        .probes
        .iter()
        .filter(|probe| probe.status == HostReadinessStatus::Ready)
        .map(|probe| host_platform_name(probe.platform, Some(probe.environment)))
        .collect();
    let verdict = if report.can_use_trail {
        format!("Ready: {}", ready.join(" + "))
    } else {
        concat!("Not ready: no platform can run Trail on ", this_host!(), ".").to_owned()
    };
    let mut lines = host_platform_lines(report);
    lines.extend(poll_exception_lines(&report.poll_exceptions));
    lines.push(String::new());
    lines.push(verdict);
    lines
}

/// What each platform still needs to have a device, as `trail setup` words it.
pub(crate) fn doctor_setup_lines(
    setup: Option<&TrailPlatformSetupSnapshot>,
    failure: Option<&TrailPlatformSetupUnavailable>,
) -> Vec<String> {
    let Some(setup) = setup else {
        let message = failure.map_or("unknown error", |failure| failure.message.as_str()).trim_matches('.');
        return vec![String::new(), format!("Setup: could not read the setup state ({message}).")];
    };
    let mut lines = vec![String::new(), "Setup:".to_owned()];
    lines.extend(setup_text::lines(setup).into_iter().map(|line| format!("  {line}")));
    lines
}

/// The observations that still read on a timer: informational, never a verdict.
pub(crate) fn poll_exception_lines(exceptions: &[ObservationPollException]) -> Vec<String> {
    if exceptions.is_empty() {
        return Vec::new();
    }
    let mut lines = vec![String::new(), "Read on a timer (the platform has no event):".to_owned()];
    lines.extend(exceptions.iter().map(|exception| {
        let platforms: Vec<String> =
            exception.platforms.iter().map(|platform| host_platform_name(*platform, None)).collect();
        let interval = if exception.interval_milliseconds % 1_000 == 0 {
            format!("{} s", exception.interval_milliseconds / 1_000)
        } else {
            format!("{} ms", exception.interval_milliseconds)
        };
        format!(
            "  {}: {} every {interval} on {}. {}",
            exception.code,
            exception.topics.join(", "),
            platforms.join(" + "),
            exception.reason
        )
    }));
    lines
}

/// The warning for a data folder that is the old Trail's `~/.trail` (a leftover `TRAIL_HOME`).
/// Only the resolved path is compared, never the folder's content.
pub(crate) fn legacy_data_home_lines(variables: &dyn Fn(&str) -> Option<String>, home_directory: &Path) -> Vec<String> {
    let daemon = resolve_daemon_executable(None, current_executable().as_deref());
    let data_home =
        trail_host::paths::resolve_data_home(variables, home_directory, daemon.as_deref(), cfg!(debug_assertions));
    if data_home != home_directory.join(".trail") {
        return Vec::new();
    }
    vec![
        String::new(),
        format!(
            "Warning: the data folder is {}, the old Trail's folder. Remove TRAIL_HOME from the environment.",
            data_home.display()
        ),
    ]
}

#[async_trait]
impl TrailRun for DoctorCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        if self.confirmation.confirm && self.fix.is_none() {
            return Err(CommandFailure::Usage("--confirm goes with --fix.".to_owned()));
        }
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation<bool> = async {
            if let Some(fix) = self.fix {
                apply(fix, self.confirmation.confirm, environment, self.json).await?;
            }
            let report = environment.host_readiness().await?;
            // The setup state is the detection `trail setup` prints, not a second set of checks; a
            // failed read is stated, never dropped.
            let (setup, failure) = match environment.platform_setup().await {
                Ok(setup) => (Some(setup), None),
                Err(error) => {
                    LOG.debug("The setup state could not be read.", &[("error", LogValue::private(&error))]);
                    (None, Some(TrailPlatformSetupUnavailable::from(&modeled_error(error))))
                }
            };
            let command_link = environment.command_link().report(None);
            let payload = DoctorPayload {
                report: &report,
                command_link: &command_link,
                setup: setup.as_ref(),
                setup_unavailable: failure.as_ref(),
            };
            let mut lines = doctor_lines(&report);
            lines.extend(doctor_setup_lines(setup.as_ref(), failure.as_ref()));
            lines.push(String::new());
            lines.extend(installation_lines(&command_link));
            let home = trail_host::paths::user_home().unwrap_or_default();
            lines.extend(legacy_data_home_lines(&|name| environment.variable(name), &home));
            output.success("doctor", &payload, self.json, &lines.join("\n"))?;
            Ok(report.can_use_trail)
        }
        .await;
        // The report is already printed; the exit code carries the verdict.
        match outcome {
            Ok(true) => Ok(()),
            Ok(false) => Err(CommandFailure::FAILED),
            Err(error) => output.finish("doctor", self.json, Err(error)),
        }
    }
}
