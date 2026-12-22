use trail_args::{Arg, arguments};

use crate::*;

arguments! {
    /// `trail update`: says whether a newer Trail exists and, with `--confirm`, has the app install it.
    pub struct UpdateCommand {
        confirm: bool = Arg::flag().help("Update this Trail when it is an app installation and a newer release exists."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl UpdateCommand {
    pub fn command() -> Command {
        Command::new("update")
            .about("Check for a newer Trail and, with --confirm, update this installation.")
            .discussion("With no option, prints the installed version, the latest release, how this Trail was installed and what to do; it changes nothing. --confirm updates an app installation: Trail Desktop installs the release and relaunches itself. A Homebrew or standalone installation only prints its own update instruction; Trail never runs it for you.")
            .parses::<Self>()
    }
}

