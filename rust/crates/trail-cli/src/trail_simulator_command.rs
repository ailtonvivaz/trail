use async_trait::async_trait;
use serde::Serialize;
use trail_args::{Arg, arguments};
use trail_client_models::{
    TrailSimulatorFeature, TrailSimulatorFeatureNotice, TrailSimulatorFeatureNoticeOrigin, TrailSimulatorFeatureUse,
    TrailSimulatorHomeLayout, TrailSimulatorHomeLayoutChange, TrailSimulatorMeasurement, TrailSimulatorProfile,
    TrailSimulatorProfileCatalog, TrailSimulatorProfileChange, TrailSimulatorProfileCondition,
    TrailSimulatorProfileSettings, TrailSimulatorProfileState,
};

use crate::environment::CommandEnvironment;
use crate::*;

pub struct SimulatorCommand;

impl SimulatorCommand {
    pub fn command() -> Command {
        Command::new("simulator")
            .about("See and change how Trail runs iOS Simulators.")
            .subcommand(ServicesCommand::command())
            .subcommand(SlimNowCommand::command())
            .subcommand(MeasureCommand::command())
    }
}

pub struct ServicesCommand;

impl ServicesCommand {
    pub fn command() -> Command {
        Command::new("services")
            .about("The system services Trail turns off in a Simulator, and who turned what on.")
            .subcommand(ServicesListCommand::command())
            .subcommand(ServicesEnableCommand::command())
            .subcommand(ServicesDisableCommand::command())
            .subcommand(ServicesResetCommand::command())
            .subcommand(ServicesOnCommand::command())
            .subcommand(ServicesOffCommand::command())
            .subcommand(ServicesClearWidgetsCommand::command())
            .subcommand(ServicesRestoreHomeCommand::command())
            .subcommand(ServicesCancelHomeCommand::command())
    }
}

arguments! {
    pub struct ServicesListCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: Option<String> = Arg::option().help("Bundle ID of an installed app: group the services by what it declares."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ServicesListCommand {
    pub fn command() -> Command {
        Command::new("list")
            .about("What is on and off, what a device is actually running, and what is waiting for an answer.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ServicesEnableCommand {
        feature: Option<String> = Arg::argument().help("Feature identifier, as `simulator services list` prints it."),
        all: bool = Arg::flag().help("Every service in the list at once."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        reason: String = Arg::option().help("What made you turn it on; it is kept with the choice.").default_value("user"),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ServicesEnableCommand {
    pub fn command() -> Command {
        Command::new("enable")
            .about("Turn a service on, or every one with --all, and keep it on for this device.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ServicesDisableCommand {
        feature: Option<String> = Arg::argument().help("Feature identifier, as `simulator services list` prints it."),
        all: bool = Arg::flag().help("Every service in the list at once."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        reason: String = Arg::option().help("What made you turn it off; it is kept with the choice.").default_value("user"),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ServicesDisableCommand {
    pub fn command() -> Command {
        Command::new("disable")
            .about("Turn a service off, or every one with --all, and keep it off for this device.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ServicesResetCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ServicesResetCommand {
    pub fn command() -> Command {
        Command::new("reset")
            .about("Load every service back now, and forget this device's own choices.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ServicesOnCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ServicesOnCommand {
    pub fn command() -> Command {
        Command::new("on")
            .about("Let Trail turn services off from now on, for one device or for all of them.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ServicesOffCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ServicesOffCommand {
    pub fn command() -> Command {
        Command::new("off").about("Leave Simulators exactly as Apple ships them.").parses::<Self>()
    }
}

arguments! {
    /// Apple's widgets on the home screen keep their own processes running. Clearing them edits the
    /// person's layout, so Trail only offers it; it lands at the next boot Trail does.
    pub struct ServicesClearWidgetsCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ServicesClearWidgetsCommand {
    pub fn command() -> Command {
        Command::new("clear-widgets")
            .about("Take Apple's widgets off a Simulator's home screen at its next boot, keeping a copy.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ServicesRestoreHomeCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ServicesRestoreHomeCommand {
    pub fn command() -> Command {
        Command::new("restore-home")
            .about("Put back a Simulator's home screen from before its widgets were cleared, at its next boot.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ServicesCancelHomeCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ServicesCancelHomeCommand {
    pub fn command() -> Command {
        Command::new("cancel-home")
            .about("Take back a home screen change that is still waiting for the next boot.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct SlimNowCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl SlimNowCommand {
    pub fn command() -> Command {
        Command::new("slim-now")
            .about("Unload the profile's services in a Simulator that is already running, writing nothing to it.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct MeasureCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        top: i64 = Arg::option().help("How many of the heaviest processes to name.").default_value("0"),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl MeasureCommand {
    pub fn command() -> Command {
        Command::new("measure").about("What a booted Simulator costs the host right now.").parses::<Self>()
    }
}

#[derive(Serialize)]
struct SimulatorServicesPayload<'a> {
    catalog: &'a TrailSimulatorProfileCatalog,
    profile: &'a TrailSimulatorProfile,
}

#[async_trait]
impl TrailRun for ServicesListCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "simulator services list";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            // `list` answers without a device (the global profile is a real answer); reading an
            // app's bundle needs the device it is installed on.
            let device = if self.app.is_none() && self.device.is_none() {
                None
            } else {
                Some(select_device(self.device.as_deref(), environment)?)
            };
            let catalog = environment.simulator_profile_catalog().await?;
            let profile = environment.simulator_profile(device.as_deref(), self.app.as_deref()).await?;
            let payload = SimulatorServicesPayload { catalog: &catalog, profile: &profile };
            output.success(COMMAND, &payload, self.json, &services_list_text(&catalog, &profile))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

/// Applies `changes` in order and reports the profile the last one left.
async fn change_profile(
    command: &str,
    changes: Vec<TrailSimulatorProfileChange>,
    device: Option<&str>,
    needs_device: bool,
    json: bool,
    environment: &dyn CommandEnvironment,
    describe: impl FnOnce(&TrailSimulatorProfile) -> String + Send,
) -> Result<(), CommandFailure> {
    let output = TrailCommandOutput::new(environment);
    let outcome: Operation = async {
        let selected = if needs_device || device.is_some() { Some(select_device(device, environment)?) } else { None };
        let mut profile = None;
        for change in changes {
            profile = Some(environment.change_simulator_profile(change, selected.as_deref()).await?);
        }
        let Some(profile) = profile else {
            return Ok(());
        };
        output.success(command, &profile, json, &describe(&profile))
    }
    .await;
    output.finish(command, json, outcome)
}

/// `enable` and `disable`: one service, or every one with `--all`.
async fn switch_services(
    feature: Option<&str>,
    all: bool,
    enabled: bool,
    device: Option<&str>,
    reason: &str,
    json: bool,
    environment: &dyn CommandEnvironment,
) -> Result<(), CommandFailure> {
    if feature.is_none() != all {
        return Err(CommandFailure::Usage("Name one service, or pass --all.".to_owned()));
    }
    let command = if enabled { "simulator services enable" } else { "simulator services disable" };
    let word = if enabled { "on" } else { "off" };
    let reason = reason.to_owned();
    let (change, what) = match feature {
        Some(feature) => {
            let what = format!("{feature} is {word}");
            let feature = feature.to_owned();
            let change = if enabled {
                TrailSimulatorProfileChange::EnableFeature { feature, reason }
            } else {
                TrailSimulatorProfileChange::DisableFeature { feature, reason }
            };
            (change, what)
        }
        None => (TrailSimulatorProfileChange::SetAll { enabled, reason }, format!("every service is {word}")),
    };
    change_profile(command, vec![change], device, true, json, environment, |profile| {
        profile_changed_text(profile, &what)
    })
    .await
}

#[async_trait]
impl TrailRun for ServicesEnableCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let feature = self.feature.as_deref();
        let device = self.device.as_deref();
        switch_services(feature, self.all, true, device, &self.reason, self.json, environment).await
    }
}

#[async_trait]
impl TrailRun for ServicesDisableCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let feature = self.feature.as_deref();
        let device = self.device.as_deref();
        switch_services(feature, self.all, false, device, &self.reason, self.json, environment).await
    }
}

#[async_trait]
impl TrailRun for ServicesResetCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let changes = vec![TrailSimulatorProfileChange::RestoreStock, TrailSimulatorProfileChange::ResetDevice];
        let device = self.device.as_deref();
        change_profile("simulator services reset", changes, device, true, self.json, environment, |profile| {
            profile_changed_text(profile, "every service is back on")
        })
        .await
    }
}

/// `on` and `off`: for one device, or with no `--device` for all of them.
async fn set_slim(
    enabled: bool,
    device: Option<&str>,
    json: bool,
    environment: &dyn CommandEnvironment,
) -> Result<(), CommandFailure> {
    let (command, what) = if enabled {
        ("simulator services on", "Trail turns services off from the next boot")
    } else {
        ("simulator services off", "stock from the next boot")
    };
    let changes = vec![TrailSimulatorProfileChange::SetSlim { enabled }];
    change_profile(command, changes, device, false, json, environment, |profile| profile_changed_text(profile, what))
        .await
}

#[async_trait]
impl TrailRun for ServicesOnCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        set_slim(true, self.device.as_deref(), self.json, environment).await
    }
}

#[async_trait]
impl TrailRun for ServicesOffCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        set_slim(false, self.device.as_deref(), self.json, environment).await
    }
}

/// Apple's widgets on the home screen keep their own processes running. Clearing them edits the
/// person's layout, so Trail only offers it; it lands at the next boot Trail does.
#[async_trait]
impl TrailRun for ServicesClearWidgetsCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let changes = vec![TrailSimulatorProfileChange::ClearAppleWidgets];
        let device = self.device.as_deref();
        let command = "simulator services clear-widgets";
        change_profile(command, changes, device, true, self.json, environment, home_layout_changed_text).await
    }
}

#[async_trait]
impl TrailRun for ServicesRestoreHomeCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let changes = vec![TrailSimulatorProfileChange::RestoreHomeLayout];
        let device = self.device.as_deref();
        let command = "simulator services restore-home";
        change_profile(command, changes, device, true, self.json, environment, home_layout_changed_text).await
    }
}

#[async_trait]
impl TrailRun for ServicesCancelHomeCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let changes = vec![TrailSimulatorProfileChange::CancelHomeLayoutChange];
        let device = self.device.as_deref();
        let command = "simulator services cancel-home";
        change_profile(command, changes, device, true, self.json, environment, home_layout_changed_text).await
    }
}

#[async_trait]
impl TrailRun for SlimNowCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let changes = vec![TrailSimulatorProfileChange::SlimNow];
        let device = self.device.as_deref();
        change_profile("simulator slim-now", changes, device, true, self.json, environment, |profile| {
            profile_changed_text(profile, "slimmed in place")
        })
        .await
    }
}

#[async_trait]
impl TrailRun for MeasureCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "simulator measure";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let measurement = environment.measure_simulator_profile(&selected, self.top).await?;
            output.success(COMMAND, &measurement, self.json, &measurement_text(&measurement))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

fn services_list_text(catalog: &TrailSimulatorProfileCatalog, profile: &TrailSimulatorProfile) -> String {
    let mode = if profile.slim_enabled { "slim" } else { "stock" };
    let mut lines = vec![format!("Simulators: {mode}, catalog v{}", catalog.version)];
    // On a build Trail has not verified it turns nothing off, whatever the settings ask for.
    let unverified_build = profile
        .state
        .as_ref()
        .filter(|state| state.condition == TrailSimulatorProfileCondition::UnsupportedRuntime)
        .map(|state| state.runtime_build.as_str());

    if let Some(device) = &profile.device_id {
        lines.push(format!("Device {device}:"));
        if let Some(build) = unverified_build {
            lines.push(format!("  services: all on, Trail has not verified this list on iOS build {build} yet"));
        } else if let Some(settings) = &profile.settings {
            let services = if settings.slim_enabled { "Trail turns some off" } else { "stock" };
            lines.push(format!("  services: {services}"));
        }
        match &profile.state {
            Some(state) => {
                lines.push(format!("  running: {}{}", state.condition.as_str(), phase_suffix(state)));
                if !state.effective_disabled.is_empty() {
                    lines.push(format!("  services off: {}", state.effective_disabled.len()));
                }
                if !state.lost.is_empty() {
                    lines.push(format!("  not honored by the guest: {}", state.lost.join(", ")));
                }
                if !state.running_but_disabled.is_empty() {
                    lines.push(format!("  disabled but still alive: {}", state.running_but_disabled.join(", ")));
                }
                for enabled in &state.live_enabled_features {
                    lines.push(format!("  {}: on, because {}", enabled.feature, enabled.reason));
                }
            }
            None => lines.push("  running: not touched by this daemon".to_owned()),
        }
        lines.extend(profile.notices.iter().map(|notice| format!("  ! {}", notice_text(notice))));
        if let Some(home) = profile.home_layout.as_ref().and_then(home_layout_text) {
            lines.push(format!("  home screen: {home}"));
        }
    }

    let settings = profile.settings.clone().unwrap_or_else(|| TrailSimulatorProfileSettings {
        slim_enabled: profile.slim_enabled,
        enabled_features: Vec::new(),
        disabled_features: Vec::new(),
        keep_labels: Vec::new(),
    });
    let row = |feature: &TrailSimulatorFeature| {
        let mark = if unverified_build.is_some() || settings.is_on(feature) { "on " } else { "off" };
        format!("  [{mark}] {}  ({} services)", feature.id, feature.labels.len())
    };
    if let Some(application) = &profile.application {
        let declared = application.declared_features();
        for usage in TrailSimulatorFeatureUse::ALL {
            let features: Vec<&TrailSimulatorFeature> = catalog
                .listed_features()
                .into_iter()
                .filter(|feature| TrailSimulatorFeatureUse::of(feature, &declared) == *usage)
                .collect();
            if features.is_empty() {
                continue;
            }
            lines.push(section_title(*usage, &application.bundle_id));
            for feature in features {
                let evidence = application
                    .features
                    .iter()
                    .find(|evidence| evidence.feature == feature.id)
                    .map(|evidence| format!("  declares {}", evidence.evidence))
                    .unwrap_or_default();
                lines.push(format!("{}{evidence}", row(feature)));
            }
        }
    } else {
        lines.push("Features:".to_owned());
        lines.extend(catalog.listed_features().into_iter().map(row));
    }
    let hidden: Vec<&str> =
        catalog.features.iter().filter(|feature| feature.hidden).map(|feature| feature.id.as_str()).collect();
    if !hidden.is_empty() {
        lines.push(format!("Always off when Trail slims a Simulator (nothing an app reaches): {}", hidden.join(", ")));
    }
    lines.join("\n")
}

fn profile_changed_text(profile: &TrailSimulatorProfile, what: &str) -> String {
    let device = profile.device_id.as_deref().unwrap_or("Simulators");
    let mut lines = vec![format!("{device}: {what}.")];
    if let Some(state) = &profile.state {
        lines.push(format!(
            "Running: {}{}, {} services off.",
            state.condition.as_str(),
            phase_suffix(state),
            state.effective_disabled.len()
        ));
        if !state.running_but_disabled.is_empty() {
            lines.push(format!("Still alive after the retries: {}.", state.running_but_disabled.join(", ")));
        }
    }
    lines.extend(profile.notices.iter().map(|notice| format!("! {}", notice_text(notice))));
    lines.join("\n")
}

fn measurement_text(measurement: &TrailSimulatorMeasurement) -> String {
    let load = format!("{:.1}", measurement.host_load_average_1m);
    let swap = megabytes(measurement.host_swap_used_bytes);
    let Some(count) = measurement.process_count.filter(|_| measurement.booted) else {
        return format!("{} is not booted. Host load {load}, swap {swap} MB.", measurement.device_id);
    };
    let mut lines = vec![
        format!(
            "{}: {count} processes, {} MB.",
            measurement.device_id,
            megabytes(measurement.physical_footprint_bytes.unwrap_or(0))
        ),
        format!("Host load {load}, swap {swap} MB."),
    ];
    for process in &measurement.heaviest {
        lines.push(format!("  {}: {} MB", process.name, megabytes(process.physical_footprint_bytes)));
    }
    lines.join("\n")
}

fn home_layout_changed_text(profile: &TrailSimulatorProfile) -> String {
    let device = profile.device_id.as_deref().unwrap_or("The Simulator");
    match profile.home_layout.as_ref().and_then(home_layout_text) {
        Some(home) => format!("{device}: {home}"),
        None => format!("{device}: home screen unchanged."),
    }
}

/// One sentence about the home screen, or `None` when there is nothing to say or offer.
fn home_layout_text(layout: &TrailSimulatorHomeLayout) -> Option<String> {
    match layout.pending {
        Some(TrailSimulatorHomeLayoutChange::ClearAppleWidgets) => {
            return Some("Apple's widgets come off at the next boot Trail does; a copy of the layout is kept. Take it back with: trail simulator services cancel-home".to_owned());
        }
        Some(TrailSimulatorHomeLayoutChange::Restore) => {
            return Some("the layout from before the widgets were cleared comes back at the next boot Trail does. Take it back with: trail simulator services cancel-home".to_owned());
        }
        None => {}
    }
    if let Some(count) = layout.apple_widgets.filter(|count| *count > 0) {
        let noun = if count == 1 { "widget" } else { "widgets" };
        let holding = layout
            .apple_widgets_footprint_bytes
            .map(|bytes| format!(", holding {} MB now", megabytes(bytes)))
            .unwrap_or_default();
        return Some(format!(
            "{count} Apple {noun}{holding}. Clear them at the next boot with: trail simulator services clear-widgets"
        ));
    }
    layout
        .can_restore
        .then(|| "Apple's widgets were cleared. Put them back with: trail simulator services restore-home".to_owned())
}

fn notice_text(notice: &TrailSimulatorFeatureNotice) -> String {
    let feature = &notice.feature;
    let evidence = &notice.evidence;
    match notice.origin {
        TrailSimulatorFeatureNoticeOrigin::Action => format!(
            "{feature} is off, so {evidence} did not run. Turn it on with: trail simulator services enable {feature}"
        ),
        TrailSimulatorFeatureNoticeOrigin::Application => format!(
            "{} looks like it uses {feature} ({evidence}), which is off. Turn it on with: trail simulator services enable {feature}",
            notice.bundle_id.as_deref().unwrap_or("the app")
        ),
    }
}

fn section_title(usage: TrailSimulatorFeatureUse, bundle_id: &str) -> String {
    match usage {
        TrailSimulatorFeatureUse::Uses => format!("{bundle_id} declares:"),
        TrailSimulatorFeatureUse::MayUse => format!("{bundle_id} may use (nothing in the bundle says):"),
        TrailSimulatorFeatureUse::DoesNotUse => {
            format!("{bundle_id} does not use (it would have to declare these):")
        }
        TrailSimulatorFeatureUse::Device => "Device:".to_owned(),
    }
}

fn phase_suffix(state: &TrailSimulatorProfileState) -> String {
    state.phase.map(|phase| format!(" ({})", phase.as_str())).unwrap_or_default()
}

fn megabytes(bytes: u64) -> u64 {
    bytes / 1_048_576
}
