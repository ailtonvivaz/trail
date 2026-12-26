//! A reachable Android device or emulator, as both providers address it.

use async_trait::async_trait;
use trail_base::{DeviceId, TrailResult};
use trail_runtime::DeviceSessionConnection;

/// One currently reachable Android device or emulator instance bound to a specific adb serial and
/// kernel boot identity. Shared by both emulator and physical Android Tool providers.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidRunningInstance {
    pub device_id: DeviceId,
    pub serial: String,
    pub boot_identity: String,
}

impl AndroidRunningInstance {
    pub fn new(device_id: DeviceId, serial: impl Into<String>, boot_identity: impl Into<String>) -> Self {
        Self { device_id, serial: serial.into(), boot_identity: boot_identity.into() }
    }
}

/// Session-scoped adb target exposed by a physical Android Session connection so Tool providers
/// address the exact adb transport and boot identity that the Session generation rides on.
#[async_trait]
pub trait AndroidToolsTargetConnection: DeviceSessionConnection {
    async fn android_tools_target(&self) -> TrailResult<AndroidRunningInstance>;
    async fn confirm_android_tools_target(&self, expected: &AndroidRunningInstance) -> TrailResult<()>;
}
