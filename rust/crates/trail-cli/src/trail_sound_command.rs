use async_trait::async_trait;
use trail_args::{Arg, arg_enum, arguments};
use trail_base::{the_host, this_host};
use trail_client_models::{SoundOutputChange, SoundOutputState};

use crate::environment::CommandEnvironment;
use crate::*;

pub struct SoundCommand;

impl SoundCommand {
    pub fn command() -> Command {
        Command::new("sound")
            .about(concat!("Choose where a device or app instance plays sound on ", the_host!(), "."))
            .discussion(concat!("A device plays on ", the_host!(), "'s current output or the one you choose. App instances start muted and keep their choice until discarded. On iOS, open with '--device-sound on' to enable playback. Muting doesn't change video recordings. Devices stay silent during agent use by default ('trail sound agents'). Sound returns two minutes after the last agent command or when you take over. Silencing an iOS Simulator needs Trail's audio driver ('trail microphone driver install'). An emulator started outside Trail always plays its own sound."))
            .subcommand(SoundStatusCommand::command())
            .subcommand(SoundMuteCommand::command())
            .subcommand(SoundUnmuteCommand::command())
            .subcommand(SoundOutputCommand::command())
            .subcommand(SoundAgentsCommand::command())
            .default_subcommand("status")
    }
}

arguments! {
    pub struct SoundOptions {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

arguments! {
    pub struct SoundStatusCommand {
        options: SoundOptions,
    }
}

impl SoundStatusCommand {
    pub fn command() -> Command {
        Command::new("status")
            .about(concat!("Show where the device plays, why it is silent and ", the_host!(), "'s outputs."))
            .parses::<Self>()
    }
}

arguments! {
    pub struct SoundMuteCommand {
        options: SoundOptions,
    }
}

impl SoundMuteCommand {
    pub fn command() -> Command {
        Command::new("mute")
            .about(concat!("Silence the device on ", the_host!(), "."))
            .discussion("While an agent uses the device, this lasts until the agent finishes. Otherwise it stays until 'trail sound unmute'.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct SoundUnmuteCommand {
        options: SoundOptions,
    }
}

impl SoundUnmuteCommand {
    pub fn command() -> Command {
        Command::new("unmute")
            .about(concat!("Hear the device on ", the_host!(), " again."))
            .discussion(
                "While an agent uses the device, you hear it until that agent finishes; the next one starts silent.",
            )
            .parses::<Self>()
    }
}

arguments! {
    pub struct SoundOutputCommand {
        options: SoundOptions,
        output: String = Arg::argument().help(concat!("system (", the_host!(), "'s current output), none (no sound, whoever uses the device) or an output's id from 'trail sound status'.")),
    }
}

impl SoundOutputCommand {
    pub fn command() -> Command {
        Command::new("output")
            .about(concat!("Choose ", the_host!(), " output the device plays on."))
            .discussion(concat!(
                "It stays with the device. If that output disconnects, the device plays on ",
                the_host!(),
                "'s current output until it is back; Bluetooth headphones are back once they are ",
                the_host!(),
                "'s current output or you choose them again."
            ))
            .parses::<Self>()
    }
}

arg_enum! {
    pub enum SoundAgentsChoice {
        Mute = "mute",
        Hear = "hear",
    }
}

arguments! {
    pub struct SoundAgentsCommand {
        options: SoundOptions,
        choice: SoundAgentsChoice = Arg::argument().help("mute (silent while an agent uses the device) or hear."),
    }
}

impl SoundAgentsCommand {
    pub fn command() -> Command {
        Command::new("agents")
            .about("Choose whether the device is silent while an agent uses it.")
            .discussion("It stays with the device, whatever its output.")
            .parses::<Self>()
    }
}

pub(crate) fn sound_output_text(state: &SoundOutputState) -> String {
    if let Some(reason) = state.unsupported_reason.as_deref() {
        return match reason {
            "physicalDevice" => "A physical device plays on its own speaker.",
            "startedOutsideTrail" => {
                "Another tool started this emulator: it plays its own sound. Restart it with Trail to change that."
            }
            _ => concat!("This device's sound output cannot be changed on ", this_host!(), "."),
        }
        .to_owned();
    }
    let output = match state.output.as_str() {
        SoundOutputState::SYSTEM => concat!(the_host!(), "'s current output"),
        _ => state.chosen_name(),
    };
    let now = match state.silence.as_deref() {
        Some("person") => "off".to_owned(),
        Some("agent") => state.recent_agent.as_ref().map_or_else(
            || "silent while an agent uses the device".to_owned(),
            |agent| format!("silent, {agent} just used the device"),
        ),
        _ => "on".to_owned(),
    };
    let away = if state.output_available {
        ""
    } else {
        concat!(", not available: plays on ", the_host!(), "'s current output")
    };
    let agents = if state.mute_for_agents { "silent while one uses the device" } else { "heard" };
    let mut lines = vec![format!("Sound: {now}"), format!("Output: {output}{away}"), format!("Agents: {agents}")];
    if state.needs_driver {
        lines.push(
            "Trail's audio driver is missing or out of date, so this device cannot be silenced: trail microphone driver install"
                .to_owned(),
        );
    }
    for output in &state.outputs {
        let current = if state.default_output.as_ref() == Some(&output.id) { " (current)" } else { "" };
        lines.push(format!("  {}  {}{current}", output.id, output.name));
    }
    lines.join("\n")
}

async fn run_sound(
    options: &SoundOptions,
    command: &str,
    change: Option<SoundOutputChange>,
    environment: &dyn CommandEnvironment,
) -> Result<(), CommandFailure> {
    let output = TrailCommandOutput::new(environment);
    let outcome: Operation = async {
        let selected = select_device(options.device.as_deref(), environment)?;
        let state = match change {
            Some(change) => environment.change_sound_output(&selected, change).await?,
            None => environment.sound_output(&selected).await?,
        };
        output.success(command, &state, options.json, &sound_output_text(&state))
    }
    .await;
    output.finish(command, options.json, outcome)
}

#[async_trait]
impl TrailRun for SoundStatusCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_sound(&self.options, "sound.status", None, environment).await
    }
}

#[async_trait]
impl TrailRun for SoundMuteCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_sound(&self.options, "sound.mute", Some(SoundOutputChange::Muted(true)), environment).await
    }
}

#[async_trait]
impl TrailRun for SoundUnmuteCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_sound(&self.options, "sound.unmute", Some(SoundOutputChange::Muted(false)), environment).await
    }
}

#[async_trait]
impl TrailRun for SoundOutputCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let change = SoundOutputChange::Output(self.output.clone());
        run_sound(&self.options, "sound.output", Some(change), environment).await
    }
}

#[async_trait]
impl TrailRun for SoundAgentsCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let change = SoundOutputChange::MuteForAgents(matches!(self.choice, SoundAgentsChoice::Mute));
        run_sound(&self.options, "sound.agents", Some(change), environment).await
    }
}
