//! The applications of a physical iPhone or iPad: inventory, details, icons, lifecycle, install
//! (with what the Mac checks before it) and the application in front.
//!
//! The application policy, the book of installed artifacts, the Session binding and the app details
//! model are in `trail-ios-device-contracts`.
#![cfg(any(target_os = "macos", target_os = "linux", windows))]

mod application_context_provider;
mod application_errors;
mod application_mapper;
mod application_provider;
mod artifact_reader;
mod host_install_failure_mapper;
mod mach_o_platform;
mod property_list;
mod provisioning_precheck;
#[cfg(test)]
mod tests;
mod wake_latch;

pub use application_context_provider::{
    IosDeviceApplicationContextProvider, IosDeviceApplicationContextProviderOptions, IosDeviceWakeUps,
};
pub use application_mapper::IosDeviceApplicationMapper;
pub use application_provider::{
    IosDeviceApplicationProvider, IosDeviceApplicationProviderOptions, IosDeviceArtifactReading, IosDevicePause,
};
pub use artifact_reader::{IosDeviceArtifactInfo, IosDeviceArtifactReader};
pub use host_install_failure_mapper::{IosDeviceHostInstallFailureMapper, IosDeviceHostInstallReading};
pub use mach_o_platform::{MachOPlatform, MachOPlatformKind};
pub use provisioning_precheck::{
    ProvisioningArtifact, ProvisioningArtifactReader, ProvisioningPrecheck, ProvisioningPrecheckResult,
};
