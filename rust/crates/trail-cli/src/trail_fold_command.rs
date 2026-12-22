use trail_args::{Arg, arg_enum, arguments};

use crate::*;

arg_enum! {
    pub enum DevicePosture {
        Folded = "folded",
        Unfolded = "unfolded",
    }
}

arg_enum! {
    pub enum DevicePose {
        Closed = "closed",
        Tent = "tent",
        Laptop = "laptop",
        Book = "book",
        Open = "open",
    }
}

arg_enum! {
    pub enum HoldOrientation {
        Portrait = "portrait",
        PortraitUpsideDown = "portraitUpsideDown",
        LandscapeLeft = "landscapeLeft",
        LandscapeRight = "landscapeRight",
    }
}

pub struct FoldCommand;

impl FoldCommand {
    pub fn command() -> Command {
        Command::new("fold")
            .about("Read or move the hinge of a foldable device (iPhone Duo, Pixel Fold).")
            .discussion("Headless: the hinge is driven from the host through the device's own controls, never through Device Hub or Simulator UI. A posture change lights another panel, so it is a geometry change: snapshots and element references taken before it are stale.")
            .subcommand(FoldStatusCommand::command())
            .subcommand(FoldSetCommand::command())
            .default_subcommand("status")
    }
}

arguments! {
    pub struct FoldStatusCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl FoldStatusCommand {
    pub fn command() -> Command {
        Command::new("status")
            .about("Show the posture of the lit panel, the hinge angle, the pose and the poses the device can hold.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct FoldSetCommand {
        posture: Option<DevicePosture> = Arg::argument().help("Target posture: folded or unfolded."),
        pose: Option<DevicePose> = Arg::option().help("Named pose instead of a posture: closed, tent, laptop, book or open."),
        angle: Option<f64> = Arg::option().help("Hinge angle in degrees, 0...180, instead of a posture."),
        orientation: Option<HoldOrientation> = Arg::option().help("Hold the device this way: portrait, portraitUpsideDown, landscapeLeft or landscapeRight."),
        sweep_ms: Option<i64> = Arg::option().help("Sweep duration in milliseconds, 0...5000. (default: 1500)"),
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl FoldSetCommand {
    pub fn command() -> Command {
        Command::new("set")
            .about("Fold to a posture, a named pose or a hinge angle, optionally held in an orientation.")
            .discussion("Exactly one target: a posture (folded 0°, unfolded 180°), --pose or --angle. A pose is the shape of the fold, apart from how the device is held: closed (0°, cover), tent (50°, cover), laptop (110°, inner), book (130°, inner) and open (180°, inner). tent and laptop are put down on their side and turn the device landscapeLeft; every other target leaves the device held as it is. --orientation holds it that way instead (open held landscapeLeft shows the iPhone Duo's inner panel tall). A posture or pose waits until the device lights its panel and fails with a timeout otherwise; a tent from an open fold closes first, because the device keeps the inner panel lit coming down. An angle only moves the hinge; the device decides which panel it lights (with hysteresis).")
            .parses::<Self>()
    }
}

arguments! {
    pub struct RotateCommand {
        orientation: HoldOrientation = Arg::argument().help("Orientation: portrait, portraitUpsideDown, landscapeLeft (top turned left) or landscapeRight."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl RotateCommand {
    pub fn command() -> Command {
        Command::new("rotate")
            .about("Hold the device in a physical orientation (any device: Simulator, Emulator or physical iPhone/Android, foldable or not).")
            .discussion("Headless, as Device Hub's orientation picker: the guest redraws for the turn, and an app that keeps one orientation stays as it is. On a physical iPhone the device turns as if held so (the UI follows unless the user's rotation lock is on). The screen geometry reports the turn a moment later, so snapshots and element references taken before it are stale.")
            .parses::<Self>()
    }
}

