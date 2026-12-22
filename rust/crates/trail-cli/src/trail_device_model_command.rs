use trail_args::{Arg, arguments};

use crate::*;

arguments! {
    /// Describes the 3D model the daemon serves for a running foldable; with `--out`
    /// downloads it, checked against its size and sha256. The daemon finds the model on the Mac
    /// (Apple's iPhone Duo model in the active Xcode); the command never reads Xcode itself.
    pub struct DeviceModelCommand {
        device: String = Arg::argument().help("Device ID, short reference, exact name, or unique platform of a running device."),
        out: Option<String> = Arg::option().help("Write the model file to this path (USDZ for the iPhone Duo, the packed skin art for an Android fold)."),
        force: bool = Arg::flag().help("With --out: replace an existing destination file."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl DeviceModelCommand {
    pub fn command() -> Command {
        Command::new("model")
            .about("Describe a foldable device's 3D model, or download it with --out.")
            .discussion("A device without a hinge fails capability_unavailable (reason device_not_foldable); a foldable whose model the Mac lacks fails capability_unavailable (reason model_unavailable).")
            .parses::<Self>()
    }
}

