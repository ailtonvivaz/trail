//! What a provider reports after restarting the device's accessibility service: whether the
//! service answered again and how long that took.

use serde::{Deserialize, Serialize};
use trail_base::DeviceId;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct AccessibilityServiceRestartPayload {
    pub recovered: bool,
    pub elapsed_milliseconds: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AccessibilityServiceRestartResult {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub recovered: bool,
    pub elapsed_milliseconds: i64,
}
