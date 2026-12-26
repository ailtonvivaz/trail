//! The provider for physical Android devices.

#![forbid(unsafe_code)]

mod android_adb_server_starter;
mod android_adb_server_steward;
mod android_device_adapter;
mod android_device_descriptor_mapper;
mod android_device_readiness_probe;
mod android_device_session_connection;
mod android_device_shell;
mod android_interface_rotation;
mod android_keyguard;
mod android_local_network_recovery;
mod android_physical_device_inventory;
mod android_physical_device_presence;
mod android_wireless_pairing;
mod android_wireless_service_browsing;
#[cfg(target_os = "linux")]
mod linux_listening_process;
#[cfg(test)]
mod test_support;
mod tools;

pub use android_adb_server_starter::*;
pub use android_adb_server_steward::*;
pub use android_device_adapter::*;
pub use android_device_descriptor_mapper::*;
pub use android_device_readiness_probe::*;
pub use android_device_session_connection::*;
pub use android_device_shell::*;
pub use android_keyguard::*;
pub use android_local_network_recovery::*;
pub use android_physical_device_inventory::*;
pub use android_physical_device_presence::*;
pub use android_wireless_pairing::*;
pub use android_wireless_service_browsing::*;
pub use tools::*;
