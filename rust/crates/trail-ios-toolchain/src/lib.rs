//! What every iOS Simulator module needs from the Mac: the commands it runs, the Xcode it drives
//! the simulator with, and CoreSimulator in this process.
//!
//! A simulator only exists on a Mac: elsewhere the crate only runs commands, which a physical iPhone's
//! modules use too.
#![cfg(any(target_os = "macos", target_os = "linux", windows))]

#[cfg(target_os = "macos")]
mod boot_identity;
mod command;
#[cfg(target_os = "macos")]
mod configuration;
mod deadline;
#[cfg(target_os = "macos")]
mod device_set_watcher;
#[cfg(target_os = "macos")]
mod discovery;
#[cfg(target_os = "macos")]
mod guest_program_executor;
#[cfg(target_os = "macos")]
mod guest_services;
#[cfg(target_os = "macos")]
mod host_screen_geometry;
pub mod native;
#[cfg(target_os = "macos")]
mod power_state;
#[cfg(target_os = "macos")]
mod property_list;
mod subprocess;
mod tail_lines;
#[cfg(target_os = "macos")]
mod toolchain;
#[cfg(target_os = "macos")]
mod toolchain_error;
#[cfg(target_os = "macos")]
mod toolchain_resolver;
#[cfg(target_os = "macos")]
mod version;
#[cfg(target_os = "macos")]
mod xcode_discovery;

#[cfg(target_os = "macos")]
pub use boot_identity::*;
pub use command::*;
#[cfg(target_os = "macos")]
pub use configuration::*;
pub use deadline::*;
#[cfg(target_os = "macos")]
pub use device_set_watcher::*;
#[cfg(target_os = "macos")]
pub use discovery::*;
#[cfg(target_os = "macos")]
pub use guest_program_executor::*;
#[cfg(target_os = "macos")]
pub use guest_services::*;
#[cfg(target_os = "macos")]
pub use host_screen_geometry::*;
#[cfg(target_os = "macos")]
pub use power_state::*;
#[cfg(target_os = "macos")]
pub use property_list::*;
pub use subprocess::{SubprocessCommandExecutor, tar_program};
#[cfg(target_os = "macos")]
pub use toolchain::*;
#[cfg(target_os = "macos")]
pub use toolchain_error::*;
#[cfg(target_os = "macos")]
pub use toolchain_resolver::*;
#[cfg(target_os = "macos")]
pub use version::*;
#[cfg(target_os = "macos")]
pub use xcode_discovery::*;

/// The log of everything that drives a simulator.
pub static LOG: trail_logging::Logger = trail_logging::Logger::new(trail_logging::Area::Ios, "simulator");
