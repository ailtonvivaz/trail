use trail_args::{Arg, arguments};

use crate::*;

pub struct BatchCommand;

impl BatchCommand {
    pub fn command() -> Command {
        Command::new("batch")
            .about("Run several known steps in one call, and read a batch by id.")
            .subcommand(BatchCommandRun::command())
            .subcommand(BatchCommandShow::command())
    }
}

arguments! {
    pub struct BatchCommandRun {
        confirmation: TrailConfirmationOptions,
        file: String = Arg::argument().help("JSON file of steps, or - for standard input."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        env: Vec<String> = Arg::option().help("A variable value, NAME=value. Repeatable; wins over --env-file and TRAIL_VAR_NAME."),
        env_file: Option<String> = Arg::option().help("A file of NAME=value lines."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl BatchCommandRun {
    pub fn command() -> Command {
        Command::new("run")
            .about("Run up to 20 steps from a JSON file (or - for standard input). Press Ctrl-C to cancel.")
            .discussion("The file is a list of steps, or an object with \"steps\". A step is one tool with its MCP arguments, plus optional id, title and timeout:\n\n  [{\"fill\": {\"query\": \"@e3\", \"text\": \"Ada\"}}, {\"tap\": {\"query\": \"Save\"}, \"timeout\": \"5s\"}]\n\nEach step runs through its own call and the batch stops at the first failure. ${NAME} in a step comes from --env, --env-file or TRAIL_VAR_NAME in the environment; its value never comes back. On a physical device, erasing app data needs --confirm.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct BatchCommandShow {
        batch_id: String = Arg::argument().help("Batch id, from `trail batch run`."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl BatchCommandShow {
    pub fn command() -> Command {
        Command::new("show")
            .about("Show a batch from the last hour by id, with the full answer of each step that ran.")
            .parses::<Self>()
    }
}

pub struct AssertCommand;

impl AssertCommand {
    pub fn command() -> Command {
        Command::new("assert")
            .about("Check a condition on screen: passed or not.")
            .subcommand(AssertElementCommand::command())
    }
}

arguments! {
    pub struct AssertElementCommand {
        until: String = Arg::argument().help("appears, disappears, actionable, or has-text."),
        value: Option<String> = Arg::argument().help("Exact accessibility ID or visible text (same as `trail tap`)."),
        selector: ElementSelectorOptions,
        text: Option<String> = Arg::option().help("Text the element must show; only with has-text."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: Option<String> = Arg::option().help("App to read. Defaults to the selected app in focus or the focused app."),
        timeout_ms: i64 = Arg::option().help("How long the condition may take, in milliseconds.").default_value("5000"),
        poll_ms: i64 = Arg::option().help("Polling interval in milliseconds.").default_value("100"),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl AssertElementCommand {
    pub fn command() -> Command {
        Command::new("element")
            .about("Check that an element appears, disappears, is actionable, or has a text. Exits 2 when it does not.")
            .discussion("Waits up to --timeout-ms for the condition, then answers passed or not. A screen that cannot be read is an error (exit 1), never a failed assertion.")
            .parses::<Self>()
    }
}

