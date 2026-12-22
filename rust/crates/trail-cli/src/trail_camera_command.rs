use trail_args::{Arg, arguments};

use crate::*;

pub struct CameraCommand;

impl CameraCommand {
    pub fn command() -> Command {
        Command::new("camera")
            .about("Inspect and control the Camera source for one device.")
            .subcommand(CameraPreviewCommand::command())
            .subcommand(CameraCodesCommand::command())
            .subcommand(CameraDescribeCommand::command())
            .subcommand(CameraSetCommand::command())
            .subcommand(CameraConfirmCommand::command())
            .subcommand(CameraClearCommand::command())
            .subcommand(CameraHealthCommand::command())
            .subcommand(CameraRestartCommand::command())
            .subcommand(CameraReleaseCommand::command())
            .subcommand(CameraHostCamerasCommand::command())
    }
}

arguments! {
    pub struct CameraPreviewCommand {
        output_path: String = Arg::argument().help("Destination image path."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        max_width: Option<i64> = Arg::option().help("Maximum output width without upscaling."),
        format: String = Arg::option().help("Image format: png or jpeg.").default_value("png"),
        force: bool = Arg::flag().help("Replace an existing destination file."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CameraPreviewCommand {
    pub fn command() -> Command {
        Command::new("preview")
            .about("Write the current injected Camera frame to a PNG or JPEG file.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CameraCodesCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CameraCodesCommand {
    pub fn command() -> Command {
        Command::new("codes")
            .about("Read QR codes from the current injected Camera frame.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CameraDescribeCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CameraDescribeCommand {
    pub fn command() -> Command {
        Command::new("describe")
            .about("Describe Camera sources, coverage, activation and runtime state.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CameraSetCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        kind: String = Arg::option().help("Source kind: image, video or webcam."),
        path: Option<String> = Arg::option().help("Absolute image or video path."),
        webcam: Option<String> = Arg::option().help("Stable host webcam identifier."),
        app: String = Arg::option().help("Application bundle identifier allowed to load Camera hooks."),
        fit: String = Arg::option().help("Composition mode: contain or cover.").default_value("contain"),
        mirror: Option<bool> = Arg::flag().inversion().help("Flip the picture horizontally, like a selfie camera. Default: on for a webcam, off for an image or video."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CameraSetCommand {
    pub fn command() -> Command {
        Command::new("set")
            .about("Set an image, video or host webcam as the Camera source.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CameraConfirmCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CameraConfirmCommand {
    pub fn command() -> Command {
        Command::new("confirm")
            .about("Confirm pending Camera activation against the current app process.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CameraClearCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CameraClearCommand {
    pub fn command() -> Command {
        Command::new("clear")
            .about("Clear Camera source and ownership without disturbing Network hooks.")
            .parses::<Self>()
    }
}

arguments! {
    /// The Mac's cameras a device can use as its camera source (`camera set --kind webcam`).
    pub struct CameraHostCamerasCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CameraHostCamerasCommand {
    pub fn command() -> Command {
        Command::new("host-cameras")
            .about("List the Mac cameras a device can use as its webcam source.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CameraHealthCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CameraHealthCommand {
    pub fn command() -> Command {
        Command::new("health")
            .about("Check Camera producer and hook health.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CameraRestartCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CameraRestartCommand {
    pub fn command() -> Command {
        Command::new("restart")
            .about("Restart the Camera producer while preserving source and hooks.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CameraReleaseCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CameraReleaseCommand {
    pub fn command() -> Command {
        Command::new("release")
            .about("Release Camera producer resources while preserving desired source state.")
            .parses::<Self>()
    }
}

