use trail_args::{Arg, arguments};

use crate::*;

pub struct DiagnosticsCommand;

impl DiagnosticsCommand {
    pub fn command() -> Command {
        Command::new("diagnostics")
            .about("Package what is needed to understand a problem with Trail on this Mac.")
            .subcommand(DiagnosticsExportCommand::command())
    }
}

arguments! {
    pub struct DiagnosticsExportCommand {
        output: Option<String> = Arg::option().help("A .zip file to write, or an existing folder to write a dated archive into (default: the current folder)."),
        note: Option<String> = Arg::option().help("Your description of the problem, saved as description.txt in the archive."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl DiagnosticsExportCommand {
    pub fn command() -> Command {
        Command::new("export")
            .about("Write one .zip to send to whoever supports you.")
            .discussion("A release build's archive holds only Trail: its log files, the recent errors in them, and typed facts (versions, states, ids, counts) about this Mac's toolchain (macOS, Xcode, CoreSimulator, runtimes), the daemon, its devices and Trail's own crashes of the last 7 days. No app name or id, project path, URL, device name, screen text or tool output. A development build's archive holds everything: also the unified log's Trail lines of the last hour, the raw tool output and the crash reports. It never starts the daemon and never copies its token, device credentials or app data.")
            .parses::<Self>()
    }
}

