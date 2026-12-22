use trail_args::{Arg, arguments};

use crate::*;

pub struct ClipboardCommand;

impl ClipboardCommand {
    pub fn command() -> Command {
        Command::new("clipboard")
            .about("Read or write the device clipboard.")
            .subcommand(ClipboardCommandRead::command())
            .subcommand(ClipboardCommandWrite::command())
    }
}

arguments! {
    pub struct ClipboardCommandRead {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ClipboardCommandRead {
    pub fn command() -> Command {
        Command::new("read")
            .about("Read exact clipboard text.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ClipboardCommandWrite {
        text: Option<String> = Arg::argument().help("Exact text to write. Omit only when using --stdin."),
        stdin: bool = Arg::flag().help("Read exact UTF-8 text from standard input."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
        confirmation: TrailConfirmationOptions,
    }
}

impl ClipboardCommandWrite {
    pub fn command() -> Command {
        Command::new("write")
            .about("Write exact clipboard text from an argument or standard input.")
            .parses::<Self>()
    }
}

