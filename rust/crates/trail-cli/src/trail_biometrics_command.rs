use trail_args::{Arg, arguments};

use crate::*;

pub struct BiometricsCommand;

impl BiometricsCommand {
    pub fn command() -> Command {
        Command::new("biometrics")
            .about("Inspect or control device biometrics.")
            .subcommand(BiometricsCommandPrompt::command())
            .subcommand(BiometricsCommandEnrollment::command())
            .subcommand(BiometricsCommandEnroll::command())
            .subcommand(BiometricsCommandUnenroll::command())
            .subcommand(BiometricsCommandMatch::command())
            .subcommand(BiometricsCommandNonMatch::command())
    }
}

arguments! {
    pub struct BiometricsCommandPrompt {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl BiometricsCommandPrompt {
    pub fn command() -> Command {
        Command::new("prompt")
            .about("Detect the active biometric prompt.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct BiometricsCommandEnrollment {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl BiometricsCommandEnrollment {
    pub fn command() -> Command {
        Command::new("enrollment")
            .about("Read biometric enrollment.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct BiometricsCommandEnroll {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl BiometricsCommandEnroll {
    pub fn command() -> Command {
        Command::new("enroll")
            .about("Enable biometric enrollment and confirm it.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct BiometricsCommandUnenroll {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl BiometricsCommandUnenroll {
    pub fn command() -> Command {
        Command::new("unenroll")
            .about("Disable biometric enrollment and confirm it.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct BiometricsCommandMatch {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl BiometricsCommandMatch {
    pub fn command() -> Command {
        Command::new("match")
            .about("Publish a matching biometric response.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct BiometricsCommandNonMatch {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl BiometricsCommandNonMatch {
    pub fn command() -> Command {
        Command::new("non-match")
            .about("Publish a non-matching biometric response.")
            .parses::<Self>()
    }
}

