//! How a device is held: its fold, its turn, its rotation lock, and a screen it protects.

use trail_base::{DeviceId, TrailResult};
use trail_device::{
    DeviceFoldChangeRequest, DeviceFoldObservation, DeviceFoldReceipt, DeviceRotationLockObservation,
    ProtectedScreenObservation,
};
use trail_runtime::{DevicePhysicalOrientation, SessionOwnerRequest};
use trail_wire::DeviceOrientationChange;

use super::DaemonApplication;
use super::signals::notify_when_done;

impl DaemonApplication {
    pub async fn get_device_fold(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<DeviceFoldObservation> {
        self.require_admission()?;
        self.runtime.get_device_fold(device_id, owner).await
    }

    pub async fn change_device_fold(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        request: DeviceFoldChangeRequest,
    ) -> TrailResult<DeviceFoldReceipt> {
        self.require_admission()?;
        let _changed = notify_when_done(&self.signals.screen_geometry, device_id);
        self.runtime.change_device_fold(device_id, owner, request).await
    }

    pub async fn get_device_rotation_lock(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<DeviceRotationLockObservation> {
        self.require_admission()?;
        self.runtime.get_device_rotation_lock(device_id, owner).await
    }

    pub async fn set_device_rotation_lock(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        automatic: bool,
    ) -> TrailResult<DeviceRotationLockObservation> {
        self.require_admission()?;
        self.runtime.set_device_rotation_lock(device_id, owner, automatic).await
    }

    pub async fn change_device_orientation(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        orientation: DevicePhysicalOrientation,
    ) -> TrailResult<DeviceOrientationChange> {
        self.require_admission()?;
        let _changed = notify_when_done(&self.signals.screen_geometry, device_id);
        self.runtime.change_device_orientation(device_id, owner, orientation).await
    }

    pub async fn get_protected_screen(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ProtectedScreenObservation> {
        self.require_admission()?;
        self.runtime.get_protected_screen(device_id, owner).await
    }
}
