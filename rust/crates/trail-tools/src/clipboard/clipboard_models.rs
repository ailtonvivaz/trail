//! The device clipboard's limits and results.

use serde::{Deserialize, Serialize};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};

pub struct ClipboardContract;

impl ClipboardContract {
    pub const MAXIMUM_UTF8_BYTES: usize = 4 * 1_024 * 1_024;

    pub fn validate(text: &str) -> TrailResult<()> {
        if text.len() > Self::MAXIMUM_UTF8_BYTES {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Clipboard text exceeds the 4 MiB UTF-8 limit.",
            )
            .detail("maximumBytes", Self::MAXIMUM_UTF8_BYTES.to_string())
            .detail("actualBytes", text.len().to_string()));
        }
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ClipboardReadResult {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClipboardWriteResult {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub byte_count: usize,
}
