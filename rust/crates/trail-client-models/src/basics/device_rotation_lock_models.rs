//! The device's own automatic rotation setting.

use serde::{Deserialize, Serialize};

use super::ResponseMetadata;

/// The device's own "rotate automatically" setting. Only a physical Android device has one; any other
/// device fails `capability_unavailable` (its topic reads `unavailable`).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceRotationLockState {
    /// The guest rotates the interface by its sensor ("Girar automaticamente" on).
    pub automatic: bool,
    /// Trail locked the rotation and still owes the user its restoration: it ends with the Session,
    /// or when the rotation is made automatic.
    pub changed_by_trail: bool,
    /// The quarter turns (0...3) the interface is locked at; absent while automatic.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub locked_turns: Option<i64>,
}

/// The rotation lock read (`device_rotation_lock`) or the state read back after a change
/// (`set_device_rotation_lock`).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DeviceRotationLockResult {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub state: DeviceRotationLockState,
    pub metadata: ResponseMetadata,
}
