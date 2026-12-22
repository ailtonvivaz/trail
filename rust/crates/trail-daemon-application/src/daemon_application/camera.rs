//! What a device's camera shows, and the Mac's cameras it can be given.

use std::collections::HashMap;
use std::sync::{Mutex, PoisonError};

use trail_base::{ChangeSignal, DeviceId, EventStream, TrailResult};
use trail_daemon_runtime::DaemonHostCameraCatalogResult;
use trail_logging::LogValue;
use trail_runtime::SessionOwnerRequest;
use trail_tools::{
    CameraCodesResult, CameraDescriptionResult, CameraPreviewRequest, CameraPreviewResult, HostCameraAuthorizationState,
};

use super::DaemonApplication;
use crate::platform_signals::LOG;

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

    /// Signals when a catalog read found the Mac's camera grant changed.
    pub fn host_camera_grant_changes(&self) -> EventStream<()> {
        self.host_camera_grants.changed.changes(None)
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
}
