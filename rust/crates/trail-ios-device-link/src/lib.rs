//! How Trail reaches a physical iPhone or iPad: usbmuxd over the cable, the paired phones found on
//! the local network, what lockdown says about them, whether they are ready to be used, their
//! physical shell and the provisioning profiles that sign what runs on them.
//!
//! Nothing here browses the local network before the user's gesture, and pair records are never
//! logged.
#![cfg(any(target_os = "macos", target_os = "linux", windows))]

mod bonjour_browsing;
mod descriptor_mapper;
mod device_registry;
mod direct_network_transport;
#[cfg(target_os = "macos")]
mod frame_resolvers;
mod local_network_path_watch;
mod lockdown;
#[cfg(target_os = "macos")]
mod native;
mod network_discovery;
mod network_heartbeat_lease;
mod network_loss_explanation;
mod pairing_auth_tag;
#[cfg(not(target_os = "macos"))]
mod portable;
mod presence_monitor;
mod profile_expiry_policy;
mod provisioning_profile;
mod provisioning_profile_decoder;
mod readiness_checks;
#[cfg(target_os = "macos")]
mod system_bonjour;
#[cfg(target_os = "macos")]
mod system_network_path_watch;
#[cfg(test)]
mod tests;
mod usbmuxd_client;
mod usbmuxd_socket;
mod usbmuxd_wire;
#[cfg(windows)]
mod windows_usb_support;

use std::sync::{Mutex, MutexGuard, PoisonError};

pub use bonjour_browsing::*;
pub use descriptor_mapper::*;
pub use device_registry::*;
pub use direct_network_transport::*;
#[cfg(target_os = "macos")]
pub use frame_resolvers::*;
pub use local_network_path_watch::*;
pub use lockdown::*;
pub use network_discovery::*;
pub use network_heartbeat_lease::*;
pub use network_loss_explanation::*;
pub use pairing_auth_tag::*;
#[cfg(not(target_os = "macos"))]
pub use portable::*;
pub use presence_monitor::*;
pub use profile_expiry_policy::*;
pub use provisioning_profile::*;
pub use provisioning_profile_decoder::*;
pub use readiness_checks::*;
#[cfg(target_os = "macos")]
pub use system_bonjour::*;
#[cfg(target_os = "macos")]
pub use system_network_path_watch::*;
pub use usbmuxd_client::*;

pub use trail_ios_device_contracts::{
    IosDeviceActivitySignal, IosDeviceFailureContext, IosDeviceFailureMapper, IosDeviceProcessStart,
    IosDeviceProcessStartSignal,
};

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every critical section leaves the state whole.
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}
