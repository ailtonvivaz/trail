//! Application permissions of an iOS Simulator: `TCC.db`, locationd and the notification
//! settings.

mod change_watcher;
mod notification_settings;
mod tool_provider;

pub use change_watcher::*;
pub use notification_settings::*;
