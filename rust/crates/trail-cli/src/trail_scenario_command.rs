use trail_args::{Arg, arguments};

use crate::*;

pub struct ScenarioCommand;

impl ScenarioCommand {
    pub fn command() -> Command {
        Command::new("scenario")
            .about("Validate, run and describe Scenario files (.trail, YAML).")
            .subcommand(ScenarioCommandValidate::command())
            .subcommand(ScenarioCommandRun::command())
            .subcommand(ScenarioCommandShow::command())
            .subcommand(ScenarioCommandCancel::command())
            .subcommand(ScenarioCommandSchema::command())
    }
}

arguments! {
    pub struct ScenarioCommandValidate {
        files: Vec<String> = Arg::argument().required().help("Scenario files."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ScenarioCommandValidate {
    pub fn command() -> Command {
        Command::new("validate")
            .about("Check Scenario files without touching a device; errors print as file:line:column.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ScenarioCommandRun {
        confirmation: TrailConfirmationOptions,
        file: String = Arg::argument().help("Scenario file."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        env: Vec<String> = Arg::option().help("A variable value, NAME=value. Repeatable; wins over --env-file and the environment."),
        env_file: Option<String> = Arg::option().help("A file of NAME=value lines."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ScenarioCommandRun {
    pub fn command() -> Command {
        Command::new("run")
            .about("Run a Scenario. On a physical device, erasing app data needs --confirm. Press Ctrl-C to cancel.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ScenarioCommandShow {
        run_id: Option<String> = Arg::argument().help("Run id. Without it, the device's Run."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ScenarioCommandShow {
    pub fn command() -> Command {
        Command::new("show")
            .about("Show a Run: the one on the device now (or the last one there), or any Run by id.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ScenarioCommandCancel {
        run_id: Option<String> = Arg::argument().help("Run id. Without it, the device's Run."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ScenarioCommandCancel {
    pub fn command() -> Command {
        Command::new("cancel")
            .about("Cancel the Run on the device, whoever started it, or a Run by id.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ScenarioCommandSchema {
        output: Option<String> = Arg::option().help("Write the schema to this file instead of standard output."),
        force: bool = Arg::flag().help("Replace --output when it exists."),
    }
}

impl ScenarioCommandSchema {
    pub fn command() -> Command {
        Command::new("schema")
            .about("Print the JSON Schema of Scenario files (for editors: yaml-language-server).")
            .parses::<Self>()
    }
}

