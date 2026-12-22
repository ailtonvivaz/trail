//! The Android adapters' log (emulator and device): the `android.*` categories, one per part.
//!
//! What it writes is Trail's own: serials, AVD names, adb and Runner outcomes, error types. The
//! adapter never logs what an app shows.

use std::fmt::Display;

use trail_logging::{Area, LogValue, Logger};

/// Which devices exist, which tools drive them, and how a Session's device is set up.
pub static DEVICE: Logger = Logger::new(Area::Android, "device");
/// Building, staging and installing the Runner APK.
pub static RUNNER_ARTIFACT: Logger = Logger::new(Area::Android, "runner.artifact");
/// The Runner's process, connection and teardown.
pub static RUNNER: Logger = Logger::new(Area::Android, "runner");
pub static STREAM: Logger = Logger::new(Area::Android, "stream");
pub static SCREENSHOT: Logger = Logger::new(Area::Android, "screenshot");
pub static DISPLAY: Logger = Logger::new(Area::Android, "display");
/// What Trail changed for TalkBack and put back.
pub static SCREEN_READER: Logger = Logger::new(Area::Android, "screen-reader");
pub static DEVICE_FRAME: Logger = Logger::new(Area::Android, "device-frame");
pub static FOLD: Logger = Logger::new(Area::Android, "fold");
pub static INPUT: Logger = Logger::new(Area::Android, "input");
pub static APPLICATIONS: Logger = Logger::new(Area::Android, "applications");
pub static LOGS: Logger = Logger::new(Area::Android, "logs");
pub static DEV_SERVER: Logger = Logger::new(Area::Android, "dev-server");

pub(crate) fn private(value: impl Display) -> LogValue {
    LogValue::private(value)
}

pub(crate) fn error_field(error: &impl Display) -> (&'static str, LogValue) {
    ("error", LogValue::private(error))
}
