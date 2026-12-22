use trail_args::{Arg, arguments};

use crate::*;

pub struct PerformanceCommand;

impl PerformanceCommand {
    pub fn command() -> Command {
        Command::new("performance")
            .about("Inspect lightweight process performance.")
            .subcommand(PerformanceSampleCommand::command())
    }
}

arguments! {
    pub struct PerformanceSampleCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: Option<String> = Arg::option().help("Bundle identifier to resolve when no PID is supplied."),
        pid: Option<i64> = Arg::option().help("Positive process ID. Overrides app and foreground targeting."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl PerformanceSampleCommand {
    pub fn command() -> Command {
        Command::new("sample")
            .about("Capture one CPU and resident-memory sample.")
            .parses::<Self>()
    }
}

