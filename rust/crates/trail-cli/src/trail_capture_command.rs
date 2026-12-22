use trail_args::{Arg, arg_enum, arguments};

use crate::*;

arg_enum! {
    pub enum CaptureAspect {
        Square = "square",
        Portrait = "portrait",
        FourByFive = "fourByFive",
        Landscape = "landscape",
    }
}

arg_enum! {
    pub enum CaptureCodec {
        Hevc = "hevc",
        H264 = "h264",
    }
}

arg_enum! {
    pub enum CapturePauses {
        Skip = "skip",
        Keep = "keep",
    }
}

arg_enum! {
    pub enum CaptureKind {
        Image = "image",
        Video = "video",
    }
}

pub struct CaptureCommand;

impl CaptureCommand {
    pub fn command() -> Command {
        Command::new("capture")
            .about("Capture the device into the gallery: an image or a video, then list, show, export, import or delete.")
            .discussion("A Capture keeps the screen raw (every panel as its native buffer lies) with how the device was: geometry, fold, the 3D view a client drew and, for a video, a timeline of actions. Frame, background, proportion and touches belong to export, framed or not. The desktop shows the same gallery.")
            .subcommand(CaptureImageCommand::command())
            .subcommand(CaptureVideoCommand::command())
            .subcommand(CaptureListCommand::command())
            .subcommand(CaptureShowCommand::command())
            .subcommand(CaptureImportCommand::command())
            .subcommand(CaptureExportCommand::command())
            .subcommand(CaptureDeleteCommand::command())
            .subcommand(CaptureSettingsCommand::command())
    }
}

arguments! {
    /// How an export looks, the same choices the desktop offers.
    pub struct CaptureExportFlags {
        framed: bool = Arg::flag().inversion().help("The device's frame around the screen (a foldable shows its 3D model).").default_value(true),
        background: Option<String> = Arg::option().help("Behind the device: #RRGGBB, or none (images only)."),
        aspect: Option<CaptureAspect> = Arg::option().help("Proportion: square, portrait (9:16), fourByFive or landscape (16:9)."),
        touches: bool = Arg::flag().inversion().help("A video's touches over the screen.").default_value(true),
        touch_color: Option<String> = Arg::option().help("The touches' color, #RRGGBB."),
        codec: Option<CaptureCodec> = Arg::option().help("A video's codec: hevc (smaller) or h264 (plays everywhere)."),
        captions: bool = Arg::flag().inversion().help("A video's screen reader speech, drawn at the bottom and as subtitles the player can show.").default_value(true),
        pauses: Option<CapturePauses> = Arg::option().help("A video's pauses, where the screen stands still in silence for 2 s or more: skip (default) or keep. Half a second at each end always plays; sound is never cut."),
    }
}

arguments! {
    pub struct CaptureImageCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: Option<String> = Arg::option().help("The app the image is of (bundle id); else the one focused on screen."),
        output: Option<String> = Arg::option().help("Also export the image to this PNG path."),
        force: bool = Arg::flag().help(help::REPLACE_AN_EXISTING_OUTPUT),
        style: CaptureExportFlags,
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CaptureImageCommand {
    pub fn command() -> Command {
        Command::new("image")
            .about("Capture the screen into the gallery; with --output, also export it there.")
            .parses::<Self>()
    }
}

pub struct CaptureVideoCommand;

impl CaptureVideoCommand {
    pub fn command() -> Command {
        Command::new("video")
            .about("Record the screen into the gallery until stopped.")
            .subcommand(CaptureVideoStartCommand::command())
            .subcommand(CaptureVideoStopCommand::command())
    }
}

arguments! {
    pub struct CaptureVideoStartCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: Option<String> = Arg::option().help("The app the video is of (bundle id); else the one focused on screen."),
        device_sound: Option<CaptureSwitch> = Arg::option().help("on|off: record the device's sound for this video; else the capture settings decide."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CaptureVideoStartCommand {
    pub fn command() -> Command {
        Command::new("start")
            .about("Start recording the device's screen (one video per device).")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CaptureVideoStopCommand {
        capture_id: String = Arg::argument().help("The Capture id `trail capture video start` printed."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CaptureVideoStopCommand {
    pub fn command() -> Command {
        Command::new("stop")
            .about("Stop a video and close its files.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CaptureListCommand {
        device: Option<String> = Arg::option().help("Only this device's Captures (device ID, short reference or exact name)."),
        kind: Option<CaptureKind> = Arg::option().help("Only images or only videos."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CaptureListCommand {
    pub fn command() -> Command {
        Command::new("list")
            .about("List the gallery, newest first.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CaptureShowCommand {
        capture: String = Arg::argument().help("A Capture id (or a unique start of one), or the path of a .trailcapture package."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CaptureShowCommand {
    pub fn command() -> Command {
        Command::new("show")
            .about("Show a Capture's files, audio gaps and recent exports by ID or .trailcapture path.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CaptureImportCommand {
        path: String = Arg::argument().help("The path of a .trailcapture package."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CaptureImportCommand {
    pub fn command() -> Command {
        Command::new("import")
            .about("Copy a .trailcapture package into the gallery, keeping its id.")
            .discussion("A package whose id the gallery already holds is not copied; the gallery's is shown.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CaptureExportCommand {
        capture: String = Arg::argument().help("A Capture id (or a unique start of one), or the path of a .trailcapture package."),
        output: Option<String> = Arg::option().help("Copy the export to this path."),
        force: bool = Arg::flag().help(help::REPLACE_AN_EXISTING_OUTPUT),
        style: CaptureExportFlags,
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CaptureExportCommand {
    pub fn command() -> Command {
        Command::new("export")
            .about("Export a Capture: an image as PNG, a video as MP4, framed or not.")
            .discussion("Framed puts the device's frame around the screen (a foldable always shows its 3D model) on the background, in the proportion, with a video's touches. Without --output the file stays beside the gallery, named after the Capture.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CaptureDeleteCommand {
        capture_i_ds: Vec<String> = Arg::argument().required().help("The Capture ids."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CaptureDeleteCommand {
    pub fn command() -> Command {
        Command::new("delete")
            .about("Delete Captures and their files.")
            .parses::<Self>()
    }
}

