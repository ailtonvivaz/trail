//! What a Session asks of the shell of its device, whoever draws it.

use std::collections::HashMap;

use async_trait::async_trait;
use trail_base::TrailResult;
use trail_runtime::{HardwareButton, PlatformDeviceFrame, ScreenGeometry};

/// A hardware button's HID usage, as the DeviceKit chrome declares it (`usagePage`, `usage`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct IosHardwareButtonUsage {
    pub page: u64,
    pub code: u64,
}

#[async_trait]
pub trait IosDeviceFrameResolving: Send + Sync {
    async fn resolve(&self, screen_geometry: &ScreenGeometry) -> TrailResult<Option<PlatformDeviceFrame>>;

    /// The device's pressable hardware buttons and their HID usages, from its DeviceKit chrome, by
    /// the job each does held as `screen_geometry` says (`None`: upright). Empty when the device
    /// type has no DeviceKit chrome.
    async fn hardware_buttons(
        &self,
        screen_geometry: Option<&ScreenGeometry>,
    ) -> TrailResult<HashMap<HardwareButton, IosHardwareButtonUsage>>;
}
