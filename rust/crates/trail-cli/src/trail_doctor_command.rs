use trail_args::{Arg, arg_enum, arguments};

use crate::*;

arg_enum! {
    pub enum DoctorFix {
        AdbServer = "adb-server",
    }
}

arguments! {
    pub struct DoctorCommand {
        json: bool = Arg::flag().help(help::JSON),
        fix: Option<DoctorFix> = Arg::option().help("Fix a problem the doctor reported before checking again. The only fix is adb-server: restart the adb server."),
        confirmation: TrailConfirmationOptions,
    }
}

impl DoctorCommand {
    pub fn command() -> Command {
        Command::new("doctor")
            .about("Check whether this Mac can run Trail's iOS and Android platforms.")
            .discussion("Read-only: runs the daemon's bounded readiness probes (starting the daemon when none is running) and never boots a device. One ready platform is enough. Exits non-zero when no platform can run Trail.")
            .parses::<Self>()
    }
}

