//! Tools of physical Android phones.

mod android_device_location_tool_provider;
mod android_device_network_tool_provider;
mod android_device_tools_provider;

pub use android_device_network_tool_provider::NETWORK_UNSUPPORTED_MESSAGE;
pub use android_device_tools_provider::{AndroidCrashInstances, AndroidDevicePlatform, AndroidDeviceToolsProvider};
