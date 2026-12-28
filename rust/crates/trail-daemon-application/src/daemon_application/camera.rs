//! What a device's camera shows, and the Mac's cameras it can be given.

use std::collections::HashMap;
use std::sync::{Mutex, PoisonError};

use trail_base::{ChangeSignal, DeviceId, EventStream, TrailResult, merged_signals};
use trail_daemon_runtime::{DaemonDeviceStateBoard, DaemonHostCameraCatalogResult};
use trail_logging::LogValue;
use trail_runtime::SessionOwnerRequest;
use trail_tools::{
    CameraActivationConfirmationResult, CameraCodesResult, CameraDescriptionResult, CameraMutationResult,
    CameraPreviewRequest, CameraPreviewResult, CameraRuntimeHealthResult, CameraSourceSelection,
    HostCameraAuthorizationState,
};

use super::DaemonApplication;
use crate::DaemonCameraState;
use crate::platform_signals::LOG;

/// The host's cameras being plugged in or out. A host that cannot tell gives none, and the
/// periodic read of the `hostCameras` topic covers the change.
pub trait HostCameraDeviceChanges: Send + Sync {
    /// A signal per camera plugged in or out.
    fn changes(&self) -> EventStream<()>;
}

/// The Mac's camera grant, as the last catalog read of each device told it. The grant changes in
/// System Settings, which tells nobody: a read that finds another answer signals the observers.
#[derive(Default)]
pub(super) struct HostCameraGrants {
    last: Mutex<HashMap<DeviceId, HostCameraAuthorizationState>>,
    changed: ChangeSignal<()>,
}

impl HostCameraGrants {
    fn note(&self, authorization: HostCameraAuthorizationState, device_id: &DeviceId) {
        let previous =
            self.last.lock().unwrap_or_else(PoisonError::into_inner).insert(device_id.clone(), authorization);
        let Some(previous) = previous.filter(|previous| *previous != authorization) else { return };
        LOG.debug(
            "Host camera grant changed; signalling the hostCameras topic",
            &[
                ("deviceId", LogValue::id(device_id)),
                ("from", LogValue::public(previous.as_str())),
                ("to", LogValue::public(authorization.as_str())),
            ],
        );
        self.changed.notify_all();
    }
}

impl DaemonApplication {
    pub async fn describe_camera(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<CameraDescriptionResult> {
        self.require_admission()?;
        self.runtime.describe_camera(device_id, owner).await
    }

    pub async fn list_host_cameras(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<DaemonHostCameraCatalogResult> {
        self.require_admission()?;
        let result = self.runtime.list_host_cameras(device_id, owner).await?;
        self.host_camera_grants.note(result.catalog.authorization, device_id);
        Ok(result)
    }

    /// Signals each camera plugged in or out, where the host tells, and each catalog read that
    /// found the camera grant changed.
    pub fn host_camera_changes(&self) -> EventStream<()> {
        let mut signals = vec![self.host_camera_grants.changed.changes(None)];
        signals.extend(self.host_camera_devices.as_ref().map(|devices| devices.changes()));
        merged_signals(signals)
    }

    pub async fn capture_camera_preview(
        &self,
        device_id: &DeviceId,
        request: &CameraPreviewRequest,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<CameraPreviewResult> {
        self.require_admission()?;
        self.runtime.capture_camera_preview(device_id, request, owner).await
    }

    pub async fn read_camera_codes(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<CameraCodesResult> {
        self.require_admission()?;
        self.runtime.read_camera_codes(device_id, owner).await
    }

    pub async fn set_camera_source(
        &self,
        device_id: &DeviceId,
        selection: CameraSourceSelection,
        owner: SessionOwnerRequest,
    ) -> TrailResult<CameraMutationResult> {
        let _work = self.admit_work()?;
        self.camera.set_source(device_id, selection, owner, None).await
    }

    pub async fn confirm_camera_active(
        &self,
        device_id: &DeviceId,
        owner: SessionOwnerRequest,
    ) -> TrailResult<CameraActivationConfirmationResult> {
        self.require_admission()?;
        self.camera.confirm_active(device_id, owner, None).await
    }

    pub async fn clear_camera(
        &self,
        device_id: &DeviceId,
        owner: SessionOwnerRequest,
    ) -> TrailResult<CameraMutationResult> {
        self.require_admission()?;
        self.camera.clear(device_id, owner, None).await
    }

    pub async fn camera_runtime_health(
        &self,
        device_id: &DeviceId,
        owner: SessionOwnerRequest,
    ) -> TrailResult<CameraRuntimeHealthResult> {
        self.require_admission()?;
        self.camera.runtime_health(device_id, owner, None).await
    }

    pub async fn restart_camera_runtime(
        &self,
        device_id: &DeviceId,
        owner: SessionOwnerRequest,
    ) -> TrailResult<CameraMutationResult> {
        self.require_admission()?;
        self.camera.restart_runtime(device_id, owner, None).await
    }

    pub async fn release_camera_runtime(
        &self,
        device_id: &DeviceId,
        owner: SessionOwnerRequest,
    ) -> TrailResult<CameraMutationResult> {
        self.require_admission()?;
        self.camera.release_runtime(device_id, owner, None).await
    }

    /// Every Camera state the Camera controller leaves each device in (the `camera` topic).
    pub fn camera_states(&self) -> &DaemonDeviceStateBoard<DaemonCameraState> {
        self.camera.states()
    }

    /// The Camera state of a device for a new `camera` observer.
    pub async fn observed_camera_state(
        &self,
        device_id: &DeviceId,
        owner: SessionOwnerRequest,
    ) -> TrailResult<DaemonCameraState> {
        self.require_admission()?;
        self.camera.observed_state(device_id, owner).await
    }
}
