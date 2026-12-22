//! What every iOS Simulator module needs from the Mac: the commands it runs, the Xcode it drives
//! the simulator with, and CoreSimulator in this process.
//!
//! A simulator only exists on a Mac, so the crate is empty elsewhere.
#![cfg(target_os = "macos")]

mod boot_identity;
mod command;
mod configuration;
mod deadline;
mod device_set_watcher;
mod discovery;
mod guest_services;
mod host_screen_geometry;
pub mod native;
mod power_state;
mod property_list;
mod subprocess;
mod tail_lines;
mod toolchain;
mod toolchain_error;
mod toolchain_resolver;
mod version;
mod xcode_discovery;

pub use boot_identity::*;
pub use command::*;
pub use configuration::*;
pub use deadline::*;
pub use device_set_watcher::*;
pub use discovery::*;
pub use guest_services::*;
pub use host_screen_geometry::*;
pub use power_state::*;
pub use property_list::*;
pub use subprocess::SubprocessCommandExecutor;
pub use toolchain::*;
pub use toolchain_error::*;
pub use toolchain_resolver::*;
pub use version::*;
pub use xcode_discovery::*;

/// The log of everything that drives a simulator.
pub static LOG: trail_logging::Logger = trail_logging::Logger::new(trail_logging::Area::Ios, "simulator");
