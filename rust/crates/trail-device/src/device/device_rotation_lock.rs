//! The device's own "rotate automatically" setting: whether the guest follows its sensor, or holds
//! the interface in the turn somebody locked it at.

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use trail_base::{DeviceId, EventStream, TrailResult};
use trail_runtime::DeviceSessionConnection;

/// The setting belongs to the device (the user, an app or another tool may have changed it); Trail
/// only knows how to undo what it changed itself. `changed_by_trail` says a restoration journal
/// exists for this device: Trail locked the rotation (turning the device through
/// `DeviceOrientationConnection` locks it) and gives the user's own setting back when the Session
/// ends, or when `set_rotation_automatic(true)` finishes that restoration earlier.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceRotationLock {
    /// The guest rotates the interface by its sensor.
    pub automatic: bool,
    /// Trail changed the setting and still owes the user its restoration.
    pub changed_by_trail: bool,
    /// The quarter turns (0...3, `Surface.ROTATION_*`) the interface is locked at; `None` while the
    /// rotation is automatic.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub locked_turns: Option<i64>,
}

/// Platform capability of a Session whose device has its own rotation lock, a physical Android device
/// (the sensor is in the user's hand). Simulators and emulators turn through
/// `DeviceOrientationConnection` and do not conform.
#[async_trait]
pub trait DeviceRotationLockConnection: DeviceSessionConnection {
    /// The setting as the device has it now (a host read, no Runner needed).
    async fn rotation_lock(&self) -> TrailResult<DeviceRotationLock>;

    /// `true` hands the rotation back to the sensor and, when Trail had changed it, finishes
    /// restoring the user's own setting; `false` locks it at the rotation the device has now.
    /// Returns once the device took it.
    async fn set_rotation_automatic(&self, automatic: bool) -> TrailResult<()>;
}

/// A rotation lock connection that can tell when the setting may have changed, so an observer
/// re-reads it on a platform signal instead of on a timer.
///
/// A signal carries no value, only "read again"; it may fire for a change the read does not show (the
/// reader drops equal values), and should not miss one it can see.
#[async_trait]
pub trait DeviceRotationLockChangeObserving: DeviceRotationLockConnection {
    /// Signals until the stream is dropped; it ends by itself when the platform source or the Session
    /// goes away.
    async fn rotation_lock_changes(&self) -> TrailResult<EventStream<()>>;
}

/// A rotation lock read with the Session that answered it.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DeviceRotationLockObservation {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub state: DeviceRotationLock,
}
