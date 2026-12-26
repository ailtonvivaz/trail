//! Crashes of a physical device's apps: watched live through the Session's tunnel and read from the
//! device's `SystemCrashLogs`.

mod cursor;
mod evidence_provider;
mod monitors;
mod processes;
mod reports;
mod watcher;

pub use cursor::*;
pub use evidence_provider::*;
pub use watcher::*;
