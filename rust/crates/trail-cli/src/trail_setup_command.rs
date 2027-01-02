use async_trait::async_trait;
use futures_util::StreamExt;
use serde::Serialize;
use trail_api as api;
use trail_args::{Arg, arg_enum, arguments};
use trail_base::THIS_HOST;
use trail_client::Refusal;
use trail_client::{TrailClientError, TrailClientErrorCode, TrailObserved, TrailProgress};
use trail_client_models::{
    DevicePlatform, TrailPlatformSetupCatalog, TrailPlatformSetupEntry, TrailPlatformSetupFailureClass,
    TrailPlatformSetupJob, TrailPlatformSetupOutcome, TrailPlatformSetupSnapshot, TrailPlatformSetupStatus,
};

use crate::environment::{CommandEnvironment, Events};
use crate::trail_observe_command::{platform_setup_message, run_observe};
use crate::*;

arg_enum! {
    pub enum SetupPlatformArgument {
        Ios = "ios",
        Android = "android",
    }
}

/// `trail setup`: what each platform needs before it has a device (iOS: the Simulator runtime and a
/// simulator, or on Windows Apple's USB service) and the daemon-owned job that gets it there. The same document and the same rules as
/// the Desktop's platform row and the MCP platform setup tools.
pub struct SetupCommand;

impl SetupCommand {
    pub fn command() -> Command {
        Command::new("setup")
            .about("See what each platform needs and set it up: on a Mac, the iOS Simulator runtime and a simulator; on Windows, Apple's USB service for a real iPhone.")
            .discussion("With no subcommand, prints one line per platform. `start` runs the platform's plan as a job owned by the Trail daemon: it keeps going if this command stops, if you close the Desktop or press ⌘Q; only quitting Trail completely stops it. Starting downloads gigabytes, so it needs --confirm; without it the command prints what it would do and stops. Starting while a job runs for that platform joins the job. Trail never installs or updates Xcode. On Windows, iOS is a real iPhone: `trail setup start ios --accept-license apple-itunes --confirm` downloads iTunes from Apple and installs only its USB service; Windows may ask for an administrator.")
            .subcommand(SetupStatusCommand::command())
            .subcommand(SetupStartCommand::command())
            .subcommand(SetupRemoveCommand::command())
            .subcommand(SetupCancelCommand::command())
            .subcommand(SetupLicenseCommand::command())
            .subcommand(SetupCatalogCommand::command())
            .subcommand(SetupWatchCommand::command())
            .subcommand(SetupDetectCommand::command())
            .default_subcommand("status")
    }
}

arguments! {
    pub struct SetupStatusCommand {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl SetupStatusCommand {
    pub fn command() -> Command {
        Command::new("status")
            .about("Print what each platform needs, the plan size and the free disk space.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct SetupDetectCommand {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl SetupDetectCommand {
    pub fn command() -> Command {
        Command::new("detect")
            .about("Check every platform again now (after installing Xcode, for example).")
            .parses::<Self>()
    }
}

arguments! {
    pub struct SetupCancelCommand {
        platform: SetupPlatformArgument = Arg::argument().help(help::IOS_ANDROID),
        component: Option<String> = Arg::option().help("Cancel this optional component's job instead (`app-instance`)."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl SetupCancelCommand {
    pub fn command() -> Command {
        Command::new("cancel").about("Cancel the platform's running setup job.").parses::<Self>()
    }
}

arguments! {
    pub struct SetupLicenseCommand {
        platform: SetupPlatformArgument = Arg::argument().help(help::IOS_ANDROID),
        id: String = Arg::argument().help("The license id `trail setup` lists."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl SetupLicenseCommand {
    pub fn command() -> Command {
        Command::new("license")
            .about("Print the text of a license a platform's setup needs accepted (see `trail setup`).")
            .parses::<Self>()
    }
}

arguments! {
    pub struct SetupCatalogCommand {
        platform: SetupPlatformArgument = Arg::argument().help(help::IOS_ANDROID),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl SetupCatalogCommand {
    pub fn command() -> Command {
        Command::new("catalog")
            .about("List the models and systems a new device can be made from (installed, download size, what is unavailable).")
            .discussion("The ids it prints are what `trail setup start <platform> --model` takes; systems are picked with --build (iOS runtime build) or --api (Android API level). Starting with --model, --build/--api or --name adds one more device, even when the platform is ready. A system lists the models it runs (`modelIds` in --json); pick the system first, then one of its models.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct SetupWatchCommand {
        once: bool = Arg::flag().help("Print the current state once and exit."),
        json: bool = Arg::flag().help("Emit one NDJSON object per message."),
    }
}

impl SetupWatchCommand {
    pub fn command() -> Command {
        Command::new("watch")
            .about("Follow the setup state of every platform until interrupted: the platformSetup topic, as trail observe.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct SetupRemoveCommand {
        platform: SetupPlatformArgument = Arg::argument().help(help::IOS_ANDROID),
        component: String = Arg::option().help("Component installed by Trail to remove (`app-instance`)."),
        json: bool = Arg::flag().help(help::JSON),
        confirmation: TrailConfirmationOptions,
    }
}

impl SetupRemoveCommand {
    pub fn command() -> Command {
        Command::new("remove")
            .about("Remove an optional component installed by Trail. Requires --confirm.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct SetupStartCommand {
        platform: SetupPlatformArgument = Arg::argument().help(help::IOS_ANDROID),
        build: Option<String> = Arg::option().help("Runtime build to install (default: the one matching the selected Xcode)."),
        model: Option<String> = Arg::option().help("Device type ID of the simulator to create (default: the newest iPhone Pro)."),
        accept_license: Vec<String> = Arg::option().help("License id to accept (repeatable); read it first with `trail setup license <platform> <id>`."),
        system_version: Option<String> = Arg::option().alias("api").help("System to set up: an Android API level (--api 36) or an iOS version from `trail setup catalog` (default: the platform's choice)."),
        name: Option<String> = Arg::option().help("Name of the device to create (default: the model's name)."),
        component: Vec<String> = Arg::option().help("Set up a component on its own. Use `platform-tools` for Android's adb or `app-instance` for app instances. Check `trail setup status` for the source and license."),
        detach: bool = Arg::flag().help("Return as soon as the job started instead of following it."),
        json: bool = Arg::flag().help(help::JSON),
        confirmation: TrailConfirmationOptions,
    }
}

impl SetupStartCommand {
    pub fn command() -> Command {
        Command::new("start")
            .about("Run the platform's setup plan (iOS on a Mac: download the Simulator runtime, create a simulator; on Windows: install Apple's USB service).")
            .discussion("Needs --confirm: the plan downloads gigabytes. Without it the command prints the steps, the download size and the disk space it needs, and exits non-zero. Without --detach it follows the job until it ends and exits 0 only when it succeeded; Ctrl-C detaches, the job keeps running in the daemon (`trail setup cancel ios` stops it). --model picks the simulator's device type (a CoreSimulator device type ID); the default is the newest iPhone Pro the runtime supports. --build picks another runtime build. --model, --build or --api (the system, see `trail setup catalog`) and --name add one more device of that combination, even when the platform is ready; the system downloads first when it is not installed.")
            .parses::<Self>()
    }
}

impl SetupPlatformArgument {
    fn platform(self) -> DevicePlatform {
        match self {
            Self::Ios => DevicePlatform::Ios,
            Self::Android => DevicePlatform::Android,
        }
    }

    fn wire(self) -> api::DevicePlatform {
        match self {
            Self::Ios => api::DevicePlatform::Ios,
            Self::Android => api::DevicePlatform::Android,
        }
    }
}

async fn report_snapshot(
    command: &str,
    detect: bool,
    json: bool,
    environment: &dyn CommandEnvironment,
) -> Result<(), CommandFailure> {
    let output = TrailCommandOutput::new(environment);
    let outcome: Operation = async {
        let snapshot =
            if detect { environment.detect_platform_setup().await? } else { environment.platform_setup().await? };
        output.success(command, &snapshot, json, &trail_setup_formatting::lines(&snapshot).join("\n"))
    }
    .await;
    output.finish(command, json, outcome)
}

#[async_trait]
impl TrailRun for SetupStatusCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        report_snapshot("setup.status", false, self.json, environment).await
    }
}

#[async_trait]
impl TrailRun for SetupDetectCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        report_snapshot("setup.detect", true, self.json, environment).await
    }
}

/// `iOS`, or `iOS app-instance` for the job of a component.
fn target_name(platform: DevicePlatform, component: Option<&str>) -> String {
    let name = trail_setup_formatting::platform_name(platform);
    component.map_or_else(|| name.to_owned(), |id| format!("{name} {id}"))
}

/// What stops this job: a component's has to be named.
fn cancel_command(job: &TrailPlatformSetupJob, platform: DevicePlatform) -> String {
    let component = job.component.as_deref().map(|id| format!(" --component {id}")).unwrap_or_default();
    format!("trail setup cancel {}{component}", platform.as_str())
}

#[derive(Serialize)]
struct SetupCancelResult<'a> {
    platform: DevicePlatform,
    #[serde(skip_serializing_if = "Option::is_none")]
    component: Option<&'a str>,
    /// The job after the cancel was asked; absent when none ran.
    #[serde(skip_serializing_if = "Option::is_none")]
    job: Option<&'a TrailPlatformSetupJob>,
}

#[async_trait]
impl TrailRun for SetupCancelCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "setup.cancel";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let platform = self.platform.platform();
            let job = environment.cancel_platform_setup(self.platform.wire(), self.component.clone()).await?;
            let component = self.component.as_deref();
            let name = target_name(platform, component);
            let human = if job.is_none() {
                format!("No {name} setup was running.")
            } else {
                format!("Cancelling the {name} setup.")
            };
            output.success(COMMAND, &SetupCancelResult { platform, component, job: job.as_ref() }, self.json, &human)
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for SetupLicenseCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "setup.license";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let license = environment.platform_setup_license(self.platform.wire(), &self.id).await?;
            output.success(COMMAND, &license, self.json, &license.text)
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[derive(Serialize)]
struct SetupCatalogResult<'a> {
    platform: DevicePlatform,
    /// Absent while the platform's toolchain is missing.
    #[serde(skip_serializing_if = "Option::is_none")]
    catalog: Option<&'a TrailPlatformSetupCatalog>,
}

#[async_trait]
impl TrailRun for SetupCatalogCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "setup.catalog";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let platform = self.platform.platform();
            let snapshot = environment.platform_setup().await?;
            let Some(entry) = snapshot.platforms.iter().find(|entry| entry.platform == platform) else {
                let name = trail_setup_formatting::platform_name(platform);
                return Err(TrailClientError::new(
                    TrailClientErrorCode::CapabilityUnavailable,
                    format!("{name} setup is not available on {THIS_HOST}."),
                )
                .into());
            };
            let payload = SetupCatalogResult { platform, catalog: entry.catalog.as_ref() };
            let human = trail_setup_formatting::catalog_lines(entry).join("\n");
            output.success(COMMAND, &payload, self.json, &human)
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for SetupWatchCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "setup.watch";
        let output = TrailCommandOutput::new(environment);
        let stream = environment.observe().platform_setup();
        let outcome = run_observe(stream, self.once, self.json, environment, platform_setup_message).await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[derive(Serialize)]
struct SetupStartResult<'a> {
    platform: DevicePlatform,
    /// False when the platform was already ready and nothing ran.
    started: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    job: Option<&'a TrailPlatformSetupJob>,
}

/// The error a finished, unsuccessful job exits with: the failure phrase, retryable when trying
/// again can help.
fn setup_failure(
    job: &TrailPlatformSetupJob,
    platform: DevicePlatform,
    entry: &TrailPlatformSetupEntry,
) -> TrailClientError {
    let message = trail_setup_formatting::finished(job, platform, Some(entry));
    match job.outcome {
        Some(TrailPlatformSetupOutcome::Cancelled {}) => {
            TrailClientError::new(TrailClientErrorCode::Cancelled, message)
        }
        Some(TrailPlatformSetupOutcome::Failed { class }) => {
            let code = match class {
                TrailPlatformSetupFailureClass::Timeout => TrailClientErrorCode::Timeout,
                TrailPlatformSetupFailureClass::InUse => TrailClientErrorCode::ClaimConflict,
                _ => TrailClientErrorCode::Internal,
            };
            TrailClientError::new(code, message).retryable(true)
        }
        _ => TrailClientError::new(TrailClientErrorCode::Internal, message).retryable(true),
    }
}

enum SetupFollowResult {
    Finished(Box<(TrailPlatformSetupJob, TrailPlatformSetupEntry)>),
    /// The person interrupted; the job goes on.
    Detached,
    /// The daemon cleared the finished job once detection read the platform ready: success.
    ClearedReady(Box<TrailPlatformSetupEntry>),
    /// The snapshot no longer carries the job and the platform is not ready.
    Lost,
}

/// Reads the `platformSetup` observation until the job `job_id` ends, reporting each state as the
/// text the progress line shows. The first snapshot arrives on subscribe, so a job that ended
/// before the subscription still resolves. That snapshot can also be the one from before the job
/// started: when the job is not in it, the daemon's current state decides.
async fn follow_setup_job(
    job_id: &str,
    platform: DevicePlatform,
    mut stream: Events<TrailObserved<api::PlatformSetupResponse>>,
    environment: &dyn CommandEnvironment,
) -> Operation<SetupFollowResult> {
    while let Some(observed) = stream.next().await {
        match observed? {
            TrailObserved::Value { value, .. } | TrailObserved::Event { value, .. } => {
                let job_in = |entry: &TrailPlatformSetupEntry| {
                    entry.job.iter().chain(&entry.component_jobs).find(|job| job.id == job_id).cloned()
                };
                let listed =
                    |snapshot: &TrailPlatformSetupSnapshot| snapshot.platforms.iter().any(|e| job_in(e).is_some());
                let mut snapshot = TrailPlatformSetupSnapshot::try_from(value).map_err(Refusal::into_client)?;
                if !listed(&snapshot) {
                    snapshot = environment.platform_setup().await?;
                }
                let Some(entry) = snapshot.platforms.iter().find(|entry| entry.platform == platform) else {
                    return Ok(SetupFollowResult::Lost);
                };
                let Some(job) = job_in(entry) else {
                    // The daemon clears a finished job once detection reads the platform ready.
                    let ready = entry.job.is_none() && entry.status == TrailPlatformSetupStatus::Ready;
                    return Ok(if ready {
                        SetupFollowResult::ClearedReady(Box::new(entry.clone()))
                    } else {
                        SetupFollowResult::Lost
                    });
                };
                if job.outcome.is_some() {
                    return Ok(SetupFollowResult::Finished(Box::new((job, entry.clone()))));
                }
                TrailProgress::note(&trail_setup_formatting::progress(&job, Some(entry))).await;
            }
            TrailObserved::Stale(_) => TrailProgress::note("Reconnecting\u{2026}").await,
            TrailObserved::Current | TrailObserved::Dropped { .. } | TrailObserved::Resynchronized => {}
        }
    }
    Ok(SetupFollowResult::Lost)
}

/// Shows the job's progress by the `platformSetup` topic (no polling) until it ends. Ctrl-C
/// detaches: the job belongs to the daemon and goes on.
async fn follow_started_setup(
    command: &str,
    component: Option<&str>,
    job: &TrailPlatformSetupJob,
    platform: DevicePlatform,
    json: bool,
    output: &TrailCommandOutput<'_>,
    environment: &dyn CommandEnvironment,
) -> Operation {
    let name = trail_setup_formatting::platform_name(platform);
    let removing = command == "setup.remove";
    let success = |fallback: String| match component {
        Some(id) if removing => format!("Removed {name} {id}."),
        Some(id) => format!("{name} {id} is ready."),
        None => fallback,
    };
    if !json {
        let action = if removing { "Removing" } else { "Setting up" };
        let target = target_name(platform, component);
        environment.write_standard_error(&format!("{action} {target} (job {}). Ctrl-C leaves it running.\n", job.id));
    }
    let stream = environment.observe().platform_setup();
    let follow = async {
        tokio::select! {
            biased;
            followed = follow_setup_job(&job.id, platform, stream, environment) => followed,
            () = environment.wait_for_interrupt() => Ok(SetupFollowResult::Detached),
        }
    };
    let stage = trail_setup_formatting::progress(job, None);
    let result = with_stage_progress(environment, json, &stage, follow).await?;
    let (shown, human) = match &result {
        SetupFollowResult::Finished(finished) => {
            let (finished, entry) = finished.as_ref();
            if !matches!(finished.outcome, Some(TrailPlatformSetupOutcome::Succeeded {})) {
                return Err(setup_failure(finished, platform, entry).into());
            }
            (finished, success(trail_setup_formatting::finished(finished, platform, Some(entry))))
        }
        SetupFollowResult::Detached => (
            job,
            format!(
                "Stopped watching. The {name} setup keeps running in the daemon; follow it with `trail setup watch`, stop it with `{}`.",
                cancel_command(job, platform)
            ),
        ),
        SetupFollowResult::ClearedReady(entry) => {
            (job, success(trail_setup_formatting::finished_ready(platform, entry)))
        }
        SetupFollowResult::Lost => {
            return Err(TrailClientError::new(
                TrailClientErrorCode::Internal,
                format!("The {name} setup job is no longer reported. Run `trail setup` to see where it stands."),
            )
            .into());
        }
    };
    let payload = SetupStartResult { platform, started: true, job: Some(shown) };
    output.success(command, &payload, json, &human)
}

#[async_trait]
impl TrailRun for SetupRemoveCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "setup.remove";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let platform = self.platform.platform();
            let job = environment
                .remove_platform_component(platform, self.component.clone(), self.confirmation.confirm)
                .await?;
            follow_started_setup(COMMAND, Some(&self.component), &job, platform, self.json, &output, environment).await
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for SetupStartCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "setup.start";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let platform = self.platform.platform();
            let name = trail_setup_formatting::platform_name(platform);
            // The daemon decides (ready, blocked, licenses, confirmation): one rule for the CLI,
            // the MCP and the Desktop. The CLI only adds how to answer a license refusal.
            let started = environment
                .start_platform_setup(
                    self.platform.wire(),
                    self.confirmation.confirm,
                    self.build.as_deref(),
                    self.model.as_deref(),
                    &self.accept_license,
                    self.system_version.as_deref(),
                    self.name.as_deref(),
                    &self.component,
                )
                .await;
            let job = match started {
                Ok(job) => job,
                Err(error) if error.code == TrailClientErrorCode::LicenseRequired => {
                    let ids = error
                        .details
                        .iter()
                        .find(|detail| detail.key == "licenses")
                        .map_or("", |detail| detail.value.as_str());
                    let message = format!(
                        "{name} setup needs these licenses accepted: {ids}. Read each with `trail setup license {} <id>`, then pass `--accept-license <id>`.",
                        platform.as_str()
                    );
                    let mut refusal = TrailClientError::new(TrailClientErrorCode::LicenseRequired, message);
                    refusal.details = error.details;
                    return Err(refusal.into());
                }
                Err(error) => return Err(error.into()),
            };
            if self.detach {
                let human = format!(
                    "Started the {name} setup (job {}). It keeps running in the daemon; follow it with `trail setup watch`, stop it with `{}`.",
                    job.id,
                    cancel_command(&job, platform)
                );
                let payload = SetupStartResult { platform, started: true, job: Some(&job) };
                return output.success(COMMAND, &payload, self.json, &human);
            }
            let component = match self.component.as_slice() {
                [id] => Some(id.as_str()),
                _ => None,
            };
            follow_started_setup(COMMAND, component, &job, platform, self.json, &output, environment).await
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}
