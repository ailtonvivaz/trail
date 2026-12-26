//! The physical iPhone side of platform setup on Windows: installs or starts Apple Mobile Device
//! Service, without which no iPhone is reached by cable.
//!
//! - `provider`: the platform setup provider.
//! - `installer_source`: where Apple serves the installer, and its size.
//! - `host`: what is asked of Windows, behind a trait.
//!
//! The rest comes by itself once the service runs: Windows Update brings the driver when an iPhone is
//! plugged in, and the iPhone asks its owner to trust the computer.
#![cfg(windows)]

mod host;
mod installer_source;
mod provider;
#[cfg(test)]
mod tests;

pub use host::{AppleUsbHost, WindowsAppleUsbHost};
pub use installer_source::{AppleInstaller, AppleInstallerSource, AppleWebsite};
pub use provider::{IosDevicePlatformSetupProvider, IosDeviceSetupParts};
