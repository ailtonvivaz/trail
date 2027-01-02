use async_trait::async_trait;
use trail_args::{Arg, arguments};
use trail_base::TrailErrorDetail;
use trail_base::{HOST_LABEL, the_host, this_host};
use trail_client::{TrailClientError, TrailClientErrorCode};
use trail_client_models::{
    MicrophoneDriverState, MicrophoneDriverStatus, MicrophonePreset, MicrophonePresetCollection, MicrophoneSelection,
    MicrophoneState,
};

use crate::environment::{CommandEnvironment, MicrophoneDriverAction};
use crate::*;

pub struct MicrophoneCommand;

impl MicrophoneCommand {
    pub fn command() -> Command {
        Command::new("microphone")
            .about("Read or change the device's microphone input.")
            .subcommand(MicrophoneGetCommand::command())
            .subcommand(MicrophoneSetCommand::command())
            .subcommand(MicrophonePresetsCommand::command())
            .subcommand(MicrophoneDriverCommand::command())
            .default_subcommand("get")
    }
}

arguments! {
    pub struct MicrophoneOptions {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

arguments! {
    pub struct MicrophoneGetCommand {
        options: MicrophoneOptions,
    }
}

impl MicrophoneGetCommand {
    pub fn command() -> Command {
        Command::new("get").about("Show supported sources, microphone activity and recent changes.").parses::<Self>()
    }
}

arguments! {
    pub struct MicrophoneSetCommand {
        options: MicrophoneOptions,
        input: MicrophoneSourceOptions,
        app: Option<String> = Arg::option().help("Bundle identifier or package name of the installed app to follow. Required except for off."),
    }
}

impl MicrophoneSetCommand {
    pub fn command() -> Command {
        Command::new("set")
            .about("Choose the device's microphone input.")
            .discussion(concat!("Check supported sources with 'trail microphone get'. --app names the app to follow; the choice covers the entire device, so a speech recognizer recording for the app hears it too. On iOS Simulator, every source needs Trail Microphone ('trail microphone driver install'). Each recording by the app plays the audio from the start, after half a second of silence. Speech takes up to 256 characters. Host plays one of ", the_host!(), "'s inputs (--input, an id from 'trail microphone get'; ", the_host!(), "'s default input without it): Trail asks for microphone access when you choose it and opens the input only while the device records. It carries the real sound around ", the_host!(), ". The app still needs its own microphone permission. Use off to restore the previous input if it hasn't changed."))
            .parses::<Self>()
    }
}

arguments! {
    pub struct MicrophoneSourceOptions {
        source: String = Arg::argument().help("Input source. Check supported sources with 'trail microphone get'."),
        path: Option<String> = Arg::option().help("Absolute path to the audio file on the host."),
        r#loop: bool = Arg::flag().help("Repeat the audio file."),
        text: Option<String> = Arg::option().help("Text to speak."),
        voice: Option<String> = Arg::option().help("Name or identifier of an installed voice."),
        language: Option<String> = Arg::option().help("Speech language code, such as en-US."),
        input: Option<String> = Arg::option().help(concat!("For host, the id of ", the_host!(), "'s input to play, from 'trail microphone get'.")),
    }
}

pub struct MicrophonePresetsCommand;

impl MicrophonePresetsCommand {
    pub fn command() -> Command {
        Command::new("presets")
            .about("Manage an app's file and speech presets: pinned ones, and the five it heard most recently.")
            .subcommand(MicrophonePresetsCommandList::command())
            .subcommand(MicrophonePresetsCommandSave::command())
            .subcommand(MicrophonePresetsCommandDelete::command())
    }
}

arguments! {
    pub struct MicrophonePresetsCommandOptions {
        app: String = Arg::option().help(help::APPLICATION_IDENTIFIER),
        json: bool = Arg::flag().help(help::JSON),
    }
}

arguments! {
    pub struct MicrophonePresetsCommandList {
        options: MicrophonePresetsCommandOptions,
    }
}

impl MicrophonePresetsCommandList {
    pub fn command() -> Command {
        Command::new("list").about("Show the app's presets.").parses::<Self>()
    }
}

arguments! {
    pub struct MicrophonePresetsCommandSave {
        options: MicrophonePresetsCommandOptions,
        input: MicrophoneSourceOptions,
        name: String = Arg::option().help("Preset name."),
        id: Option<String> = Arg::option().help("ID of a preset to update."),
        pinned: bool = Arg::flag().inversion().help("Keep it until deleted.").default_value(true),
    }
}

impl MicrophonePresetsCommandSave {
    pub fn command() -> Command {
        Command::new("save")
            .about("Save file or speech settings without changing the active source.")
            .discussion("A saved preset is pinned: kept until deleted. With --id, saving renames, changes or pins a preset, a recent one included; --no-pinned returns it to the recent ones.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct MicrophonePresetsCommandDelete {
        options: MicrophonePresetsCommandOptions,
        confirmation: TrailConfirmationOptions,
        preset_id: String = Arg::argument().help("Preset ID from 'microphone presets list'."),
    }
}

impl MicrophonePresetsCommandDelete {
    pub fn command() -> Command {
        Command::new("delete").about("Delete a saved preset from the app's library.").parses::<Self>()
    }
}

pub struct MicrophoneDriverCommand;

impl MicrophoneDriverCommand {
    pub fn command() -> Command {
        Command::new("driver")
            .about("Check, install or remove Trail Microphone, the virtual input iOS Simulators hear.")
            .subcommand(MicrophoneDriverCommandStatus::command())
            .subcommand(MicrophoneDriverCommandInstall::command())
            .subcommand(MicrophoneDriverCommandRemove::command())
            .default_subcommand("status")
    }
}

arguments! {
    pub struct MicrophoneDriverCommandOptions {
        json: bool = Arg::flag().help(help::JSON),
    }
}

arguments! {
    /// Changing the driver restarts Core Audio, which leaves every open simulator without sound.
    pub struct MicrophoneDriverCommandRestartOptions {
        restart_simulators: bool = Arg::flag().help("Afterwards, restart the open simulators that lost sound with the change."),
    }
}

arguments! {
    pub struct MicrophoneDriverCommandStatus {
        options: MicrophoneDriverCommandOptions,
    }
}

impl MicrophoneDriverCommandStatus {
    pub fn command() -> Command {
        Command::new("status").about("Show whether Trail Microphone is installed. Never prompts.").parses::<Self>()
    }
}

arguments! {
    pub struct MicrophoneDriverCommandInstall {
        options: MicrophoneDriverCommandOptions,
        restart: MicrophoneDriverCommandRestartOptions,
    }
}

impl MicrophoneDriverCommandInstall {
    pub fn command() -> Command {
        Command::new("install")
            .about("Install or update Trail Microphone.")
            .discussion("Shows the macOS administrator prompt and restarts Core Audio, which interrupts sound on the Mac for a moment and leaves open simulators without sound until they restart; --restart-simulators restarts them afterwards. Every source on an iOS Simulator needs it.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct MicrophoneDriverCommandRemove {
        options: MicrophoneDriverCommandOptions,
        restart: MicrophoneDriverCommandRestartOptions,
        confirmation: TrailConfirmationOptions,
    }
}

impl MicrophoneDriverCommandRemove {
    pub fn command() -> Command {
        Command::new("remove")
            .about("Remove Trail Microphone.")
            .discussion("Shows the macOS administrator prompt and restarts Core Audio, which interrupts sound on the Mac for a moment and leaves open simulators without sound until they restart; --restart-simulators restarts them afterwards. Requires --confirm.")
            .parses::<Self>()
    }
}

impl MicrophoneSourceOptions {
    fn selection(&self, app: Option<&str>) -> MicrophoneSelection {
        MicrophoneSelection {
            source: self.source.clone(),
            application_id: app.map(str::to_owned),
            path: self.path.clone(),
            r#loop: self.r#loop.then_some(true),
            text: self.text.clone(),
            voice: self.voice.clone(),
            language: self.language.clone(),
            input: self.input.clone(),
        }
    }
}

pub(crate) fn microphone_description(state: &MicrophoneState) -> String {
    let device = &state.device_id;
    match state.unsupported_reason.as_deref() {
        Some("physicalDevice") => return "Microphone simulation is unavailable on physical devices.".to_owned(),
        Some("androidCaptureUnavailable") => {
            return "Trail can't confirm that an app is recording on this Android Emulator.".to_owned();
        }
        Some("driverRequired") => {
            return format!(
                "Install Trail Microphone to simulate a microphone in {device}: trail microphone driver install"
            );
        }
        Some("restartRequired") => {
            return format!(
                "{device} has had no sound since the Mac's sound restarted. Restart it to simulate a microphone: trail devices restart {device}"
            );
        }
        Some(_) => return format!("Microphone simulation is unavailable on {device}."),
        None => {}
    }
    if state.source == "testSignal" {
        let mut lines = vec![format!("Microphone for {device}"), "Source: simulated test signal".into()];
        if !state.supported_sources.is_empty() {
            lines.push(format!("Supported sources: {}", state.supported_sources.join(", ")));
        }
        if let Some(app) = &state.application_id {
            lines.push(format!("App: {app}"));
        }
        lines.push(if state.injecting { "The app is recording." } else { "The app is not recording." }.into());
        if let Some(count) = state.completed_recordings {
            lines.push(format!("Completed recordings since launch: {count}"));
        }
        return lines.join("\n");
    }
    let mut lines = vec![
        format!("Microphone for {device}"),
        format!("Source: {}", state.source),
        format!("Supported sources: {}", state.supported_sources.join(", ")),
        format!("{HOST_LABEL} microphone access: {}", state.permission),
    ];
    if let Some(application) = &state.application_id {
        lines.push(format!("App: {application}"));
    }
    let selected = state
        .selection
        .as_ref()
        .and_then(|selection| selection.input.as_ref())
        .or_else(|| state.default_input.as_ref().filter(|_| state.source == "host"));
    if let Some(input) = selected.and_then(|selected| state.inputs.iter().find(|input| &input.id == selected)) {
        lines.push(format!("Input: {}", input.name));
    }
    if let Some(duration) = state.audio_duration {
        lines.push(format!("Audio length: {} s", swift_double(duration)));
    }
    if let Some(level) = state.level {
        lines.push(format!("Input level: {}", swift_double(level)));
    }
    if state.injecting {
        lines.push("The app is recording.".to_owned());
    } else if matches!(state.source.as_str(), "file" | "speech" | "host") {
        lines.push("Waiting for the app to record".to_owned());
    }
    if state.source == "releasing" {
        lines.push("Use off again to restore the previous input.".to_owned());
    } else if state.pending {
        lines.push("Waiting for a source".to_owned());
    }
    if !state.inputs.is_empty() {
        lines.push(format!("{HOST_LABEL} inputs (--input):"));
        for input in &state.inputs {
            let default = if state.default_input.as_ref() == Some(&input.id) { " (default)" } else { "" };
            lines.push(format!("  {}\t{}{default}", input.id, input.name));
        }
    }
    for event in &state.history {
        let time = chrono::DateTime::from_timestamp(event.timestamp.floor() as i64, 0)
            .map_or_else(String::new, |instant| instant.format("%Y-%m-%dT%H:%M:%SZ").to_string());
        let mut line = format!("{time} {} {}", event.source, event.kind);
        if let Some(duration) = event.duration {
            line += &format!(" ({} s)", swift_double(duration));
        }
        if let Some(detail) = event.text.as_ref().or(event.file_name.as_ref()) {
            line += &format!(" {}", quoted_text(detail));
        }
        lines.push(line);
    }
    lines.join("\n")
}

async fn run_microphone(
    options: &MicrophoneOptions,
    command: &str,
    selection: Option<MicrophoneSelection>,
    environment: &dyn CommandEnvironment,
) -> Result<(), CommandFailure> {
    let output = TrailCommandOutput::new(environment);
    let outcome: Operation = async {
        let selected = select_device(options.device.as_deref(), environment)?;
        let state = match selection {
            Some(selection) => environment.set_microphone(&selected, selection).await?,
            None => environment.microphone(&selected).await?,
        };
        output.success(command, &state, options.json, &microphone_description(&state))
    }
    .await;
    output.finish(command, options.json, outcome)
}

#[async_trait]
impl TrailRun for MicrophoneGetCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_microphone(&self.options, "microphone.get", None, environment).await
    }
}

#[async_trait]
impl TrailRun for MicrophoneSetCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let selection = self.input.selection(self.app.as_deref());
        run_microphone(&self.options, "microphone.set", Some(selection), environment).await
    }
}

fn presets_text(collection: &MicrophonePresetCollection, app: &str) -> String {
    if collection.presets.is_empty() {
        return format!("No microphone presets saved for {app}.");
    }
    collection
        .presets
        .iter()
        .map(|preset| {
            let input = &preset.selection;
            let detail = input.path.as_deref().or(input.text.as_deref()).unwrap_or_default();
            format!(
                "{}\t{}\t{}\t{}\t{}",
                preset.id,
                if preset.pinned { "pinned" } else { "recent" },
                preset.name,
                input.source,
                quoted_text(detail)
            )
        })
        .collect::<Vec<_>>()
        .join("\n")
}

fn report_presets(
    output: &TrailCommandOutput<'_>,
    command: &str,
    options: &MicrophonePresetsCommandOptions,
    collection: &MicrophonePresetCollection,
) -> Operation {
    output.success(command, collection, options.json, &presets_text(collection, &options.app))
}

#[async_trait]
impl TrailRun for MicrophonePresetsCommandList {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "microphone.presets.list";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let collection = environment.applications().microphone_presets(&self.options.app).await?;
            report_presets(&output, COMMAND, &self.options, &collection)
        }
        .await;
        output.finish(COMMAND, self.options.json, outcome)
    }
}

#[async_trait]
impl TrailRun for MicrophonePresetsCommandSave {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "microphone.presets.save";
        let preset = MicrophonePreset {
            id: self.id.clone().unwrap_or_default(),
            name: self.name.clone(),
            selection: self.input.selection(Some(&self.options.app)),
            pinned: self.pinned,
            used_at: None,
        };
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let collection = environment.applications().save_microphone_preset(preset).await?;
            report_presets(&output, COMMAND, &self.options, &collection)
        }
        .await;
        output.finish(COMMAND, self.options.json, outcome)
    }
}

fn confirmation_required(message: &str, effect: &str, summary: String) -> TrailClientError {
    let mut error = TrailClientError::new(TrailClientErrorCode::ConfirmationRequired, message);
    error.details = vec![TrailErrorDetail::new("effect", effect), TrailErrorDetail::new("summary", summary)];
    error
}

#[async_trait]
impl TrailRun for MicrophonePresetsCommandDelete {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "microphone.presets.delete";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let app = &self.options.app;
            if !self.confirmation.confirm {
                return Err(confirmation_required(
                    "Deleting a microphone preset requires --confirm.",
                    "delete_microphone_preset",
                    format!("Delete microphone preset {} for {app}.", self.preset_id),
                )
                .into());
            }
            let collection = environment.applications().delete_microphone_preset(app, &self.preset_id).await?;
            report_presets(&output, COMMAND, &self.options, &collection)
        }
        .await;
        output.finish(COMMAND, self.options.json, outcome)
    }
}

fn driver_description(state: &MicrophoneDriverState) -> String {
    let status = match state.status {
        MicrophoneDriverStatus::Installed => "Trail Microphone: installed.",
        MicrophoneDriverStatus::Missing => "Trail Microphone: not installed. Run trail microphone driver install.",
        MicrophoneDriverStatus::Outdated => "Trail Microphone: outdated. Run trail microphone driver install.",
        MicrophoneDriverStatus::NotLoaded => {
            "Trail Microphone: installed but not loaded. Restart the Mac if it stays not loaded."
        }
    };
    if state.simulators_without_sound.is_empty() {
        return status.to_owned();
    }
    let names: Vec<String> = state
        .simulators_without_sound
        .iter()
        .map(|simulator| format!("{} ({})", simulator.name, simulator.device_id))
        .collect();
    format!(
        "{status}\nNo sound until restarted, since the Mac's sound restarted: {}. Restart each with trail devices restart <device>.",
        names.join(", ")
    )
}

/// The status, or the change `action` asks for; `confirmed` is false for a change still to be
/// confirmed.
async fn run_driver(
    command: &str,
    action: Option<(MicrophoneDriverAction, bool)>,
    confirmed: bool,
    json: bool,
    environment: &dyn CommandEnvironment,
) -> Result<(), CommandFailure> {
    if action.is_some() && confirmed && !json {
        // macOS words the administrator prompt itself and names traild, so say what it is for.
        environment.write_standard_error(
            "macOS will ask for an administrator password to change Trail Microphone in /Library/Audio/Plug-Ins/HAL.\n",
        );
    }
    let output = TrailCommandOutput::new(environment);
    let outcome: Operation = async {
        let state = match action {
            None => environment.microphone_driver().await?,
            Some(_) if !confirmed => {
                return Err(confirmation_required(
                    "Removing Trail Microphone requires --confirm.",
                    "remove_microphone_driver",
                    concat!("Remove Trail Microphone from ", this_host!(), ".").to_owned(),
                )
                .into());
            }
            Some((action, restart)) => environment.change_microphone_driver(action, restart).await?,
        };
        output.success(command, &state, json, &driver_description(&state))
    }
    .await;
    output.finish(command, json, outcome)
}

#[async_trait]
impl TrailRun for MicrophoneDriverCommandStatus {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_driver("microphone.driver.status", None, true, self.options.json, environment).await
    }
}

#[async_trait]
impl TrailRun for MicrophoneDriverCommandInstall {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let action = (MicrophoneDriverAction::Install, self.restart.restart_simulators);
        run_driver("microphone.driver.install", Some(action), true, self.options.json, environment).await
    }
}

#[async_trait]
impl TrailRun for MicrophoneDriverCommandRemove {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let action = (MicrophoneDriverAction::Remove, self.restart.restart_simulators);
        let confirmed = self.confirmation.confirm;
        run_driver("microphone.driver.remove", Some(action), confirmed, self.options.json, environment).await
    }
}
