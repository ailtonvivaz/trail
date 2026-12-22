use trail_args::{Arg, Parsing, arguments};

use crate::*;

pub struct ScreenCommand;

impl ScreenCommand {
    pub fn command() -> Command {
        Command::new("screen")
            .about("Look at the screen: its geometry, or an image of it. Nothing is saved; `trail capture image` keeps one in the gallery.")
            .subcommand(ScreenInfoCommand::command())
            .subcommand(ScreenImageCommand::command())
            .subcommand(ScreenProtectedCommand::command())
            .default_subcommand("info")
    }
}

arguments! {
    pub struct ScreenInfoCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ScreenInfoCommand {
    pub fn command() -> Command {
        Command::new("info").about("Read the current screen geometry and orientation.").parses::<Self>()
    }
}

arguments! {
    pub struct ScreenProtectedCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ScreenProtectedCommand {
    pub fn command() -> Command {
        Command::new("protected")
            .about(
                "Say whether the screen is one the device keeps out of capture (black in screenshots and the stream).",
            )
            .parses::<Self>()
    }
}

arguments! {
    pub struct ScreenImageCommand {
        output_path: String = Arg::argument().help("Destination path: .png or .jpg/.jpeg gives that format (native needs .png)."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        force: bool = Arg::flag().help("Replace an existing destination file."),
        vision: Option<String> = Arg::option().help("Show the screen as a vision difference sees it: blurred, protan, deutan, tritan, or grayscale."),
        level: Option<i64> = Arg::option().help("With --vision: color severity or blur intensity, 0 through 10."),
        resolution: Option<String> = Arg::option().help("default: longest side 1024 px (JPEG q0.75 for .jpg). native: the captured PNG, full size, .png path only."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ScreenImageCommand {
    pub fn command() -> Command {
        Command::new("image")
            .about("Write the screen as it is now to an image file, to look at (longest side 1024 px; --resolution native: full size PNG); nothing goes to the gallery.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct SnapshotCommand {
        app: Option<String> = Arg::option().help("App identifier. Omit to read the focused surface."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help("Emit the full canonical snapshot as one stable JSON result envelope."),
        include: Vec<String> = Arg::option().parsing(Parsing::UpToNextOption).help("Rarely needed: keyboard (its keys as lines) and offscreen (elements past the screen as lines with their side). Comma or space separated."),
    }
}

impl SnapshotCommand {
    pub fn command() -> Command {
        Command::new("snapshot")
            .about("Read the screen of an app: one line per element; --json gives the full canonical snapshot.")
            .parses::<Self>()
    }
}
