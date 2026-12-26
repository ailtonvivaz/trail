//! Showing a device in the platform's own simulator application.

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use trail_base::{Capabilities, DeviceId, TrailResult};

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DevicePresentationReceipt {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
}

impl DevicePresentationReceipt {
    pub fn new(device_id: DeviceId) -> Self {
        Self { device_id }
    }
}

/// Optional adapter capability: show an already discovered device in the platform's own simulator
/// application.
///
/// This is a host presentation, not a device operation: it creates no Session, starts no Runner and
/// never runs implicitly. Trail never opens the application on its own.
#[async_trait]
pub trait DevicePresentationProvider: Capabilities {
    async fn present_device(&self, device_id: &DeviceId) -> TrailResult<DevicePresentationReceipt>;
}
