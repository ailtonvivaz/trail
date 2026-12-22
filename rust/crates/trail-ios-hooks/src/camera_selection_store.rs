use std::path::PathBuf;

use serde::{Deserialize, Serialize};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::IosSimulatorConfiguration;
use trail_tools::CameraSourceSelection;

use crate::files::{remove_if_present, write_atomically};
use crate::hooks_paths::IosSimulatorHooksPaths;

#[derive(Serialize, Deserialize)]
struct Envelope {
    version: u32,
    #[serde(rename = "deviceID")]
    device_id: String,
    selection: CameraSourceSelection,
}

const VERSION: u32 = 1;

/// The Camera source a person chose for one iOS Simulator device, kept on disk so it outlives the
/// daemon: the choice is the person's intent and the host producer can be rebuilt from it. Only the
/// intent is stored; whether the app is attached is always derived again from the hook handshake and
/// the live process.
///
/// It sits next to the device's other hook state, one versioned envelope per device, written
/// atomically. A record that cannot be read or is from another version is reported, not guessed at.
#[derive(Debug, Clone)]
pub(crate) struct IosSimulatorCameraSelectionStore {
    configuration: IosSimulatorConfiguration,
}

impl IosSimulatorCameraSelectionStore {
    pub(crate) fn new(configuration: IosSimulatorConfiguration) -> Self {
        Self { configuration }
    }

    /// `None` when nothing was saved. An error when a record exists but cannot be used.
    pub(crate) fn load(&self, device_id: &DeviceId) -> TrailResult<Option<CameraSourceSelection>> {
        let target = self.path(device_id);
        if !target.exists() {
            return Ok(None);
        }
        let mismatch = |message: &str| {
            TrailError::new(TrailErrorCode::ProtocolMismatch, message).detail("deviceId", device_id.as_str())
        };
        let envelope: Envelope = std::fs::read(&target)
            .ok()
            .and_then(|data| serde_json::from_slice(&data).ok())
            .ok_or_else(|| mismatch("The iOS Camera selection record could not be read."))?;
        if envelope.version != VERSION || envelope.device_id != device_id.as_str() {
            return Err(mismatch("The iOS Camera selection record is from another Trail version."));
        }
        Ok(Some(envelope.selection))
    }

    pub(crate) fn save(&self, selection: &CameraSourceSelection, device_id: &DeviceId) -> TrailResult<()> {
        let target = self.path(device_id);
        let envelope =
            Envelope { version: VERSION, device_id: device_id.as_str().to_owned(), selection: selection.clone() };
        let write = || -> std::io::Result<()> {
            if let Some(parent) = target.parent() {
                std::fs::create_dir_all(parent)?;
            }
            write_atomically(&target, &serde_json::to_vec(&envelope)?)
        };
        write().map_err(|_| unavailable("The iOS Camera selection could not be saved.", device_id))
    }

    pub(crate) fn remove(&self, device_id: &DeviceId) -> TrailResult<()> {
        remove_if_present(&self.path(device_id))
            .map_err(|_| unavailable("The iOS Camera selection could not be removed.", device_id))
    }

    fn path(&self, device_id: &DeviceId) -> PathBuf {
        IosSimulatorHooksPaths::new(&self.configuration, device_id.native_identifier())
            .directory
            .join("camera-selection.json")
    }
}

fn unavailable(message: &str, device_id: &DeviceId) -> TrailError {
    TrailError::new(TrailErrorCode::HostTransportUnavailable, message)
        .retryable(true)
        .detail("deviceId", device_id.as_str())
}
