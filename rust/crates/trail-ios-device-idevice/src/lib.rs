//! The physical iPhone over the device library (`trail-idevice`): usbmuxd, lockdown, the CoreDevice tunnel and
//! the services behind it. The library moves bytes and reports facts; the decisions live above the traits this
//! crate implements.

#![cfg(any(target_os = "macos", target_os = "linux", windows))]

mod channel;
mod direct_network;
mod generation;
mod library;
mod lockdown_reader;
mod logs;
#[allow(unsafe_code)]
mod native;
mod regional;
mod remote_ax;
mod serial;
mod services;
mod state_tools;
mod stream;
#[cfg(test)]
mod tests;

pub use direct_network::IdeviceDirectNetworkTransport;
pub use generation::{IdeviceGeneration, IdeviceGenerationOpener};
pub use library::TrailIdeviceLibrary;
pub use lockdown_reader::IdeviceLockdownReader;

use trail_logging::{Area, Logger};

pub(crate) static LIBRARY_LOG: Logger = Logger::new(Area::Ios, "idevice-library");
pub(crate) static GENERATION_LOG: Logger = Logger::new(Area::Ios, "idevice-generation");
pub(crate) static STREAM_LOG: Logger = Logger::new(Area::Ios, "idevice-stream");
pub(crate) static AUDIO_LOG: Logger = Logger::new(Area::Ios, "idevice-audio");
pub(crate) static CHANNEL_LOG: Logger = Logger::new(Area::Ios, "idevice-channel");
pub(crate) static SERVICES_LOG: Logger = Logger::new(Area::Ios, "idevice-services");
pub(crate) static STATE_LOG: Logger = Logger::new(Area::Ios, "idevice-state-tools");
pub(crate) static LOGS_LOG: Logger = Logger::new(Area::Ios, "idevice-logs");
pub(crate) static REMOTE_AX_LOG: Logger = Logger::new(Area::Ios, "idevice-remote-ax");
