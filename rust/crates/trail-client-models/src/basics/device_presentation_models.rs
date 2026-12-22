//! Showing a device's own window on the host.

use serde::{Deserialize, Serialize};

use super::ResponseMetadata;

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DevicePresentationResult {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    pub metadata: ResponseMetadata,
}
