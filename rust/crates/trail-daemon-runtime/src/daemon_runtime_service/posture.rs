//! How a device is held: its fold, its turn, its rotation lock, and a screen it protects.

use std::time::Instant;

use trail_base::{DeviceId, TrailResult};
use trail_device::{
    DeviceFoldChangeRequest, DeviceFoldObservation, DeviceFoldReceipt, DevicePhysicalOrientation,
    DeviceRotationLockObservation, ProtectedScreenObservation,
};
use trail_runtime::SessionOwnerRequest;
use trail_wire::DeviceOrientationChange;

use super::DaemonRuntimeService;

impl DaemonRuntimeService {
    pub async fn get_device_fold(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<DeviceFoldObservation> {
        self.read(device_id, owner, |access| async move { access.fold_state().await }).await
    }

    pub async fn change_device_fold(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        request: DeviceFoldChangeRequest,
    ) -> TrailResult<DeviceFoldReceipt> {
        self.change(device_id, owner, |access| {
            let request = request.clone();
            async move { access.change_fold(request).await }
        })
        .await
    }

    /// The device's own rotation lock ("rotate automatically"); `capability_unavailable` on a
    /// device without one.
    pub async fn get_device_rotation_lock(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<DeviceRotationLockObservation> {
        self.read(device_id, owner, |access| async move { access.rotation_lock().await }).await
    }

    /// Turns the rotation automatic or locks it at its current turn, and reads the setting back in
    /// the same Session.
    pub async fn set_device_rotation_lock(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        automatic: bool,
    ) -> TrailResult<DeviceRotationLockObservation> {
        self.change(device_id, owner, |access| async move {
            access.set_rotation_automatic(automatic).await?;
            access.rotation_lock().await
        })
        .await
    }

    /// Holds the device in `orientation` (any device the platform can turn, foldable or not).
    pub async fn change_device_orientation(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        orientation: DevicePhysicalOrientation,
    ) -> TrailResult<DeviceOrientationChange> {
        let started = Instant::now();
        let receipt =
            self.change(device_id, owner, |access| async move { access.set_device_orientation(orientation).await })
                .await?;
        Ok(DeviceOrientationChange {
            device_id: device_id.clone(),
            receipt,
            orientation,
            duration_nanoseconds: u64::try_from(started.elapsed().as_nanos()).unwrap_or(u64::MAX),
        })
    }

    pub async fn get_protected_screen(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ProtectedScreenObservation> {
        self.read(device_id, owner, |access| async move { access.protected_screen().await }).await
    }
}
