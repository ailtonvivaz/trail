use trail_args::{Arg, Parsing, arguments};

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
        Command::new("get")
            .about("Read the settings.")
            .parses::<Self>()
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
        Command::new("set")
            .about("Change language, region, time zone or time together.")
            .parses::<Self>()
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

