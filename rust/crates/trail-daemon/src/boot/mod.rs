//! `traild` itself: configuration, the boot's files and the run from start to stop.

mod android_fold_model_source;
mod daemon_boot_resources;
mod daemon_composition;
#[cfg(target_os = "macos")]
mod devicectl;
#[cfg(any(target_os = "linux", windows))]
mod emulator_sound;
#[cfg(all(target_os = "macos", target_arch = "aarch64"))]
mod instance_setup;
#[cfg(any(target_os = "macos", target_os = "linux", windows))]
mod ios_device_network;
#[cfg(any(target_os = "macos", target_os = "linux", windows))]
mod ios_device_platform;
#[cfg(target_os = "macos")]
mod ios_device_sound;
#[cfg(target_os = "macos")]
mod ios_platform;
mod trail_daemon_bootstrap;
mod trail_daemon_configuration;
#[cfg(target_os = "macos")]
mod xcode_model_source;

pub use daemon_boot_resources::*;
pub use daemon_composition::*;
pub use trail_daemon_bootstrap::*;
pub use trail_daemon_configuration::*;
