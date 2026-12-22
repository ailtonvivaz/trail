//! What a device and its apps tell about themselves: logs, crashes, performance and app data, and
//! the host watchers that say when to read again.

#![forbid(unsafe_code)]

mod app_data;
mod context;
mod crashes;
pub mod dates;
mod file_tree_watcher;
mod logs;
mod performance;
mod process_exit_watcher;
mod subscription;
mod text;

pub use app_data::*;
pub use context::DiagnosticsContext;
pub use crashes::*;
pub use file_tree_watcher::*;
pub use logs::*;
pub use performance::*;
pub use process_exit_watcher::*;
pub use subscription::{CloseSubscription, Subscription};
