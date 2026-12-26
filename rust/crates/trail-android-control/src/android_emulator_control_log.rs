//! The emulator's control channel (gRPC): `android.emulator-control`.

use trail_logging::{Area, Logger};

pub(crate) static LOG: Logger = Logger::new(Area::Android, "emulator-control");
