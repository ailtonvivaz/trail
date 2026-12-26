//! The Android Emulator's tools: the shared adb and Runner tools plus what only it has.

mod android_camera_emulator_locator;
mod android_emulator_tools_provider;

pub use android_camera_emulator_locator::{
    AndroidCameraDiscoveryLocator, AndroidCameraEmulatorLocating, AndroidCameraEmulatorTarget,
    emulator_control_unavailable,
};
pub use android_emulator_tools_provider::{AndroidEmulatorPlatform, AndroidEmulatorToolsProvider, no_device_changes};
