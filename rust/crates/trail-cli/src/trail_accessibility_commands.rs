use trail_args::{Arg, Parsing, arg_enum, arguments};

use crate::*;

arg_enum! {
    pub enum AccessibilityTreeDetail {
        Standard = "standard",
        Full = "full",
    }
}

pub struct AccessibilityCommand;

impl AccessibilityCommand {
    pub fn command() -> Command {
        Command::new("accessibility")
            .about("Inspect the VoiceOver-facing accessibility surface.")
            .subcommand(AccessibilityTreeCommand::command())
            .subcommand(AccessibilityHitTestCommand::command())
            .subcommand(AccessibilitySettingsCommand::command())
            .subcommand(AccessibilitySettingSetCommand::command())
            .subcommand(AccessibilitySettingsRestoreCommand::command())
            .subcommand(AccessibilityServiceRestartCommand::command())
    }
}

arguments! {
    pub struct AccessibilitySettingsCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        fast: bool = Arg::flag().help("Read only the three fast host-backed settings."),
        snapshot: Option<String> = Arg::option().help("Write the raw restorable snapshot to this file."),
        overwrite: bool = Arg::flag().help("Overwrite the snapshot file if it exists."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl AccessibilitySettingsCommand {
    pub fn command() -> Command {
        Command::new("settings")
            .about("Read the device platform's accessibility settings and their current values.")
            .discussion("Lists only the settings the platform has (iOS has no display size; Android has no reduce transparency or button shapes). Values are the platform's own steps: iOS text size XS…XXXL and AX1…AX5; Android text size 0.85x…2x and display size in dpi.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct AccessibilitySettingSetCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        key: String = Arg::option().help("Accessibility setting key."),
        value: String = Arg::option().help("One of the setting's steps, as `accessibility settings` lists them."),
        json: bool = Arg::flag().help(help::JSON),
        confirmation: TrailConfirmationOptions,
    }
}

impl AccessibilitySettingSetCommand {
    pub fn command() -> Command {
        Command::new("set")
            .about("Apply and confirm one accessibility setting of the device.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct AccessibilitySettingsRestoreCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        from: String = Arg::option().help("Snapshot file path, or - for standard input."),
        json: bool = Arg::flag().help(help::JSON),
        confirmation: TrailConfirmationOptions,
    }
}

impl AccessibilitySettingsRestoreCommand {
    pub fn command() -> Command {
        Command::new("restore")
            .about("Restore and confirm a previously saved full settings snapshot.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct AccessibilityServiceRestartCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
        confirmation: TrailConfirmationOptions,
    }
}

impl AccessibilityServiceRestartCommand {
    pub fn command() -> Command {
        Command::new("restart-service")
            .about("Restart the accessibility service of a physical iPhone that went silent.")
            .discussion("For a device whose tree answers accessibility_service_unresponsive: kills the iPhone's accessibility daemon (axauditd) and waits for it to answer again. The screen reader and the Accessibility Inspector restart and the screen may be unreadable for a few seconds. Needs your yes for the Session: pass --confirm after reading what the command printed. Any other device fails capability_unavailable.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct AccessibilityTreeCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        detail: AccessibilityTreeDetail = Arg::option().help("standard (default) or full.").default_value("standard"),
        app: Option<String> = Arg::option().help("Keep only elements of this bundle identifier or package."),
        include: Vec<String> = Arg::option().parsing(Parsing::UpToNextOption).help("Layers to keep beside the lean default: keyboard, offscreen, system (comma or space separated)."),
        output: Option<String> = Arg::option().help("Write the JSON tree to this file instead of printing it."),
        overwrite: bool = Arg::flag().help("Overwrite the output file if it exists."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl AccessibilityTreeCommand {
    pub fn command() -> Command {
        Command::new("tree")
            .about("Capture the canonical accessibility tree.")
            .discussion("The tree the screen reader exposes, nested, with frames normalized to the screen, one trait list on iOS and Android and the reader's order (readingOrder). For accessibility work; to drive the app, use `trail snapshot`. --detail standard (default) collapses empty wrapper groups and leaves platform names out; full keeps every group and platform name. The tree is lean by default: no keyboard, nothing off screen, no status bar; --include keyboard,offscreen,system brings them back (off-screen elements say which side).")
            .parses::<Self>()
    }
}

arguments! {
    pub struct AccessibilityHitTestCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        x: f64 = Arg::option().help("Normalized horizontal coordinate in 0...1."),
        y: f64 = Arg::option().help("Normalized vertical coordinate in 0...1."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl AccessibilityHitTestCommand {
    pub fn command() -> Command {
        Command::new("hit-test")
            .about("Inspect the accessibility element at one normalized screen point.")
            .parses::<Self>()
    }
}

