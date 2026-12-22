use trail_args::{Arg, arguments};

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
        Command::new("get")
            .about("Show supported sources, microphone activity and recent changes.")
            .parses::<Self>()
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
            .discussion("Check supported sources with 'trail microphone get'. --app names the app to follow; the choice covers the entire device, so a speech recognizer recording for the app hears it too. On iOS Simulator, every source needs Trail Microphone ('trail microphone driver install'). Each recording by the app plays the audio from the start, after half a second of silence. Speech takes up to 256 characters. Host plays one of the Mac's inputs (--input, an id from 'trail microphone get'; the Mac's default input without it): Trail asks for microphone access when you choose it and opens the input only while the device records. It carries real sound from around the Mac: select it only when a person asks, never as an automation step. The app still needs its own microphone permission. Use off to restore the previous input if it hasn't changed.")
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
        input: Option<String> = Arg::option().help("For host, the id of the Mac's input to play, from 'trail microphone get'."),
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
        Command::new("list")
            .about("Show the app's presets.")
            .parses::<Self>()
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
        Command::new("delete")
            .about("Delete a saved preset from the app's library.")
            .parses::<Self>()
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
        Command::new("status")
            .about("Show whether Trail Microphone is installed. Never prompts.")
            .parses::<Self>()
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

