//! The physical iPhone and iPad provider (`ios-device:<UDID>`): which devices are present, and a
//! Session over one tunnel generation with its screen, input, perception, applications and tools.
#![cfg(any(target_os = "macos", target_os = "linux", windows))]

mod adapter;
mod connection;
mod orientation_watch;
#[cfg(test)]
mod tests;

pub use adapter::{IosDeviceAdapter, IosDeviceAdapterParts, IosDevicePreparing, PhysicalDeviceVoiceOver};
pub use connection::{
    IosDeviceAccessibilityTreeMapper, IosDeviceApplicationInventorySignals, IosDeviceChannelSignal,
    IosDeviceInterfaceTurn, IosDeviceSessionConnection, IosDeviceSessionParts, IosDeviceSettingsSignals,
    IosDeviceStateRestorer,
};
pub use orientation_watch::{IosDeviceOrientationRead, IosDeviceOrientationWatch};
pub use trail_ios_device_stream::IosDeviceSoundMonitor;
