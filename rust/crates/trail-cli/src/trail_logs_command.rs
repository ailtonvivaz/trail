use trail_args::{Arg, arg_enum, arguments};

use crate::*;

arg_enum! {
    pub enum LogSourceArgument {
        System = "system",
        Js = "js",
        Javascript = "javascript",
    }
}

arguments! {
    pub struct LogsCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: Option<String> = Arg::option().help("Bundle identifier whose logs are read."),
        limit: i64 = Arg::option().help("Maximum number of log entries to return.").default_value("200"),
        seconds: i64 = Arg::option().help("Look back this many seconds.").default_value("30"),
        json: bool = Arg::flag().help(help::JSON),
        follow: bool = Arg::flag().help("Follow new log entries until interrupted."),
        source: Option<LogSourceArgument> = Arg::option().help("Only this source: system (the platform log) or js (a React Native app's console; needs --app)."),
    }
}

impl LogsCommand {
    pub fn command() -> Command {
        Command::new("logs")
            .about("Read or follow logs from one device or application.")
            .subcommand(LogsExportCommand::command())
            .parses::<Self>()
    }
}

arguments! {
    /// `trail logs export`: the device's own log archive (physical iPhone only), the explicit and slow companion of
    /// `trail logs`, which only reports what Trail has already seen of a physical iPhone's log.
    pub struct LogsExportCommand {
        archive: String = Arg::option().help("Folder to write the .logarchive into; created when it does not exist."),
        lookback: Option<i64> = Arg::option().help("Reach back this many seconds; default: everything the device keeps."),
    }
}

impl LogsExportCommand {
    pub fn command() -> Command {
        Command::new("export")
            .about("Write the device's log archive (.logarchive) to a folder (physical iPhone only).")
            .discussion("The device builds the archive itself: it takes tens of seconds and can produce hundreds of MB. Open the result with Console.app or `log show --archive`. Any other device answers physical_unsupported.")
            .parses::<Self>()
    }
}

