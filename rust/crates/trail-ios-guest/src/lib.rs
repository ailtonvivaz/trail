//! What runs for Trail around the inside of an iOS Simulator: its log streams, the guest tools
//! built for it, the application in front, its regional settings and VoiceOver.
//!
//! A simulator only exists on a Mac, so the crate is empty elsewhere.
#![cfg(target_os = "macos")]

mod application_context_provider;
mod core_simulator_status_bar;
mod darwin_notification_watcher;
mod front_board;
mod guest_helper;
mod json;
mod line_splitter;
mod log_stream;
mod native;
mod process_identity;
mod record_name;
mod regional;
mod resident_guest_helper;
mod resident_process;
mod status_bar_clock;
mod voice_over;

pub use application_context_provider::*;
pub use core_simulator_status_bar::*;
pub use darwin_notification_watcher::*;
pub use front_board::*;
pub use guest_helper::*;
pub use log_stream::*;
pub use process_identity::*;
pub use regional::*;
pub use resident_guest_helper::*;
pub use resident_process::*;
pub use status_bar_clock::*;
pub use voice_over::*;
