use trail_args::{Arg, arguments};

use crate::*;

arguments! {
    pub struct ToolsCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ToolsCommand {
    pub fn command() -> Command {
        Command::new("tools")
            .about("List Tool capabilities available for one device.")
            .parses::<Self>()
    }
}

