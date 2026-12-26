use async_trait::async_trait;
use trail_args::{Arg, Parsing, arguments};
use trail_base::TrailErrorDetail;
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::{
    RegionalChangeResult, RegionalChanges, RegionalClock, RegionalSettings, RegionalTimeMode, RegionalTimeZone,
    Timestamp,
};

use crate::environment::CommandEnvironment;
use crate::*;

pub struct RegionalCommand;

impl RegionalCommand {
    pub fn command() -> Command {
        Command::new("regional")
            .about("Read or change the device's language, region, time zone and time.")
            .discussion("iOS restarts the home screen for a language, region or time zone change and reopens the app under test when it was open; its clock is the Mac's, so a custom time goes on the status bar only. Android applies everything live. A physical iPhone takes one language (restarts the home screen ~5 s later), the region at once; its time zone is read only (iOS ignores a write of it: change it on the device, in Settings > General > Date & Time). --dry-run says what would happen.")
            .subcommand(RegionalCommandGet::command())
            .subcommand(RegionalCommandChange::command())
            .subcommand(RegionalCommandAuto::command())
    }
}

arguments! {
    pub struct RegionalCommandGet {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl RegionalCommandGet {
    pub fn command() -> Command {
        Command::new("get").about("Read the settings.").parses::<Self>()
    }
}

arguments! {
    pub struct RegionalCommandChange {
        language: Vec<String> = Arg::option().help("Preferred language, BCP 47; repeat for the order (pt-BR, en-US)."),
        region: Option<String> = Arg::option().help("Region, ISO 3166-1 (BR). iOS only; Android takes the language's."),
        time_zone: Option<String> = Arg::option().help("Time zone, IANA (America/Sao_Paulo)."),
        time: Option<String> = Arg::option().help("Custom time, ISO 8601 (2026-12-24T23:59:00-03:00)."),
        time_mode: Option<String> = Arg::option().help("Where the custom time goes: statusBar (iOS), application (iOS), manual (Android). Default: the device's only custom mode."),
        relaunch_arguments: Vec<String> = Arg::option().parsing(Parsing::UpToNextOption).help("Launch arguments the app reopens with."),
        dry_run: bool = Arg::flag().help("Say what would change and its effect; change nothing."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl RegionalCommandChange {
    pub fn command() -> Command {
        Command::new("set").about("Change language, region, time zone or time together.").parses::<Self>()
    }
}

arguments! {
    pub struct RegionalCommandAuto {
        time_zone: bool = Arg::flag().help("Automatic time zone."),
        time: bool = Arg::flag().help("Automatic time."),
        dry_run: bool = Arg::flag().help("Say what would change and its effect; change nothing."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl RegionalCommandAuto {
    pub fn command() -> Command {
        Command::new("auto")
            .about("Back to the automatic time zone or time (the Mac's on iOS, the network's on Android).")
            .parses::<Self>()
    }
}

/// The mode asked for, or the device's only custom one. It runs once the device answered, so a
/// refusal is a typed client error.
fn custom_mode(name: Option<&str>, settings: &RegionalSettings) -> TrailClientResult<RegionalTimeMode> {
    let custom: Vec<RegionalTimeMode> =
        settings.capabilities.time_modes.iter().copied().filter(RegionalTimeMode::uses_custom_time).collect();
    if custom.is_empty() {
        let mut error = TrailClientError::new(
            TrailClientErrorCode::CapabilityUnavailable,
            "This device keeps automatic time; it takes no custom time.",
        );
        error.details = vec![TrailErrorDetail::new("platform", settings.capabilities.platform.as_str())];
        return Err(error);
    }
    let invalid = |message: String| TrailClientError::new(TrailClientErrorCode::InvalidArgument, message);
    let accepted = custom.iter().map(RegionalTimeMode::as_str).collect::<Vec<_>>().join(" or ");
    if let Some(name) = name {
        return RegionalTimeMode::from_raw(name)
            .filter(|mode| custom.contains(mode))
            .ok_or_else(|| invalid(format!("This device takes --time-mode {accepted}.")));
    }
    match custom.as_slice() {
        [only] => Ok(*only),
        _ => Err(invalid(format!("Choose --time-mode {accepted}."))),
    }
}

fn regional_text(settings: &RegionalSettings) -> String {
    let zone = match &settings.time_zone {
        RegionalTimeZone::Automatic => format!("{} (automatic)", settings.effective_time_zone),
        RegionalTimeZone::Identifier(identifier) => identifier.clone(),
    };
    let time = match settings.clock.mode {
        RegionalTimeMode::Automatic => "automatic".to_owned(),
        mode => {
            let custom = settings.clock.custom_time.map(|at| at.to_string()).unwrap_or_default();
            format!("{} {custom}", mode.as_str())
        }
    };
    format!(
        "Languages: {}\nRegion: {}\nTime zone: {zone}\nTime: {time}",
        settings.languages.join(", "),
        settings.region.as_deref().unwrap_or("-")
    )
}

fn change_text(result: &RegionalChangeResult) -> String {
    if result.pending.is_empty() {
        return "Nothing to change: the device already has it.".to_owned();
    }
    let effect = if result.effect.is_immediate() {
        "applies now".to_owned()
    } else {
        [
            result.effect.restarts_home_screen.then_some("restarts the home screen"),
            result.effect.relaunches_application.then_some("reopens the app if open"),
        ]
        .into_iter()
        .flatten()
        .collect::<Vec<_>>()
        .join(" and ")
    };
    let Some(receipt) = &result.receipt else {
        return format!("Would change; {effect}.");
    };
    let mut lines = vec!["Changed.".to_owned()];
    if receipt.restarted_home_screen {
        lines.push("Home screen restarted.".to_owned());
    }
    if let Some(app) = &receipt.relaunched_application_id {
        lines.push(format!("Reopened {app}."));
    }
    lines.push(regional_text(&result.settings));
    lines.join("\n")
}

#[async_trait]
impl TrailRun for RegionalCommandGet {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.regional().read_regional(&selected).await?;
            output.success("regional.get", &result, self.json, &regional_text(&result.settings))
        }
        .await;
        output.finish("regional.get", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for RegionalCommandChange {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let usage = |message: &str| CommandFailure::Usage(message.to_owned());
        let time = self
            .time
            .as_deref()
            .map(|text| {
                Timestamp::parse(text)
                    .ok_or_else(|| usage("--time takes ISO 8601 with a zone, like 2026-12-24T23:59:00-03:00."))
            })
            .transpose()?;
        // A mode with no custom time would be dropped silently.
        if self.time_mode.is_some() && time.is_none() {
            return Err(usage("--time-mode needs --time."));
        }
        if self.language.is_empty() && self.region.is_none() && self.time_zone.is_none() && time.is_none() {
            return Err(usage("Give at least one of --language, --region, --time-zone or --time."));
        }
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let mut clock = None;
            if let Some(time) = time {
                let settings = environment.regional().read_regional(&selected).await?.settings;
                let mode = custom_mode(self.time_mode.as_deref(), &settings)?;
                clock = Some(RegionalClock { mode, custom_time: Some(time) });
            }
            let changes = RegionalChanges {
                languages: (!self.language.is_empty()).then(|| self.language.clone()),
                region: self.region.clone(),
                time_zone: self.time_zone.clone().map(RegionalTimeZone::Identifier),
                clock,
            };
            let result = environment
                .regional()
                .change_regional(&selected, changes, &self.relaunch_arguments, self.dry_run)
                .await?;
            output.success("regional.set", &result, self.json, &change_text(&result))
        }
        .await;
        output.finish("regional.set", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for RegionalCommandAuto {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        if !self.time_zone && !self.time {
            return Err(CommandFailure::Usage("Give --time-zone, --time or both.".to_owned()));
        }
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let changes = RegionalChanges {
                languages: None,
                region: None,
                time_zone: self.time_zone.then_some(RegionalTimeZone::Automatic),
                clock: self.time.then_some(RegionalClock::AUTOMATIC),
            };
            let result = environment.regional().change_regional(&selected, changes, &[], self.dry_run).await?;
            output.success("regional.auto", &result, self.json, &change_text(&result))
        }
        .await;
        output.finish("regional.auto", self.json, outcome)
    }
}
