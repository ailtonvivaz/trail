//! The physical iPhone and iPad provider (`ios-device:<UDID>`): which devices are present, and a
//! Session over one tunnel generation with its screen, input, perception, applications and tools.
#![cfg(target_os = "macos")]

mod adapter;
mod connection;
mod orientation_watch;
#[cfg(test)]
mod tests;

pub use adapter::{IosDeviceAdapter, IosDeviceAdapterParts, PhysicalDeviceVoiceOver};
pub use connection::{
    IosDeviceAccessibilityTreeMapper, IosDeviceApplicationInventorySignals, IosDeviceChannelSignal,
    IosDeviceInterfaceTurn, IosDeviceSessionConnection, IosDeviceSessionParts, IosDeviceSettingsSignals,
    IosDeviceStateRestorer,
};
pub use orientation_watch::{IosDeviceOrientationRead, IosDeviceOrientationWatch};
