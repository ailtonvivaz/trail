use trail_args::{Arg, arguments};

use crate::*;

/// `trail crash`: the crash collection the daemon keeps, the same one the desktop
/// shows. Every value is what the evidence said; nothing is guessed.
pub struct CrashCommand;

impl CrashCommand {
    pub fn command() -> Command {
        Command::new("crash")
            .about("List, show, export or clear the crashes Trail saw (and found in the system's reports).")
            .discussion("A crash is recorded the moment the process dies (provisional) and completes when the system's crash report arrives (seconds later). An action or wait that meets a crash fails with application_crashed and carries the crash id; `trail crash show <id> --wait 20` waits for the full report.")
            .subcommand(CrashListCommand::command())
            .subcommand(CrashShowCommand::command())
            .subcommand(CrashExportCommand::command())
            .subcommand(CrashClearCommand::command())
    }
}

arguments! {
    pub struct CrashListCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: Option<String> = Arg::option().help("Only this app's crashes (bundle id / package)."),
        since: Option<String> = Arg::option().help("Only crashes since: a duration (30s, 10m, 2h, 1d) or an ISO 8601 instant."),
        all: bool = Arg::flag().help("System processes too."),
        limit: Option<i64> = Arg::option().help("At most this many (1–1000, default 50)."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CrashListCommand {
    pub fn command() -> Command {
        Command::new("list")
            .about("The crashes in the collection, newest first: the user's apps unless --all.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CrashShowCommand {
        crash: String = Arg::argument().help("A crash id, or a unique start of one."),
        full: bool = Arg::flag().help("The whole crashed thread, exception and JavaScript frames, and the sources."),
        wait: Option<i64> = Arg::option().help("Wait up to this many seconds (≤ 30) for a provisional crash's system report."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CrashShowCommand {
    pub fn command() -> Command {
        Command::new("show")
            .about("Show one crash: message, exception, stack trace and the raw sources it was built from.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CrashExportCommand {
        crash: String = Arg::argument().help("A crash id, or a unique start of one."),
        output: String = Arg::option().help("The folder to write the export into."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CrashExportCommand {
    pub fn command() -> Command {
        Command::new("export")
            .about("Copy a crash's crash.json and its raw system reports into a new folder.")
            .discussion("The folder is named after the crash and created inside --output; an existing export is never overwritten.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CrashClearCommand {
        crash_i_ds: Vec<String> = Arg::argument().help("Crash ids (or unique starts); none means every crash matching the filters."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: Option<String> = Arg::option().help("Only this app's crashes (bundle id / package)."),
        all: bool = Arg::flag().help("System processes too."),
        yes: bool = Arg::flag().help("Confirm the deletion."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CrashClearCommand {
    pub fn command() -> Command {
        Command::new("clear")
            .about("Delete crashes from the collection: the given ids, or every crash matching the filters.")
            .discussion("Without ids, every crash of the user's apps (narrowed by --device and --app) is deleted; --all includes system processes. The system keeps its own reports; Trail remembers them so they never come back.")
            .parses::<Self>()
    }
}

