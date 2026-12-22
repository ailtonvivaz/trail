//! The tools of an iOS Simulator: permissions, biometrics, clipboard, location, regional settings
//! and VoiceOver, joined with the other domains into its Tool provider.
//!
//! A simulator only exists on a Mac, so the crate is empty elsewhere.
#![cfg(target_os = "macos")]

mod accessibility;
mod biometrics;
mod clipboard;
mod location;
mod permissions;
mod provider;
mod regional;
mod screen_reader;
#[cfg(test)]
mod tests;
mod tool_provider;

pub use biometrics::{IosSimulatorBiometricSensorReading, IosSimulatorHostBiometricSensor};
pub use clipboard::IosSimulatorClipboardRoute;
pub use permissions::*;
pub use provider::{IosSimulatorToolsProvider, PROVIDER_ID};
pub use screen_reader::*;
pub use trail_ios_diagnostics::IosSimulatorToolsPolicy;
