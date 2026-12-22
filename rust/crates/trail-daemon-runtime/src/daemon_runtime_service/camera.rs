//! The camera an app sees on a device.

use trail_base::{DeviceId, EventStream, TrailResult};
use trail_runtime::SessionOwnerRequest;
use trail_session::DeviceSessionAccess;
use trail_tools::{
    CameraActivationConfirmationResult, CameraCodesResult, CameraDescriptionResult, CameraMutationResult,
    CameraPreviewRequest, CameraPreviewResult, CameraRuntimeHealthResult, CameraSourceSelection, HostCameraCatalog,
};

use super::DaemonRuntimeService;

/// The host's cameras a device may be given, and the Session that listed them.
#[derive(Debug, Clone, PartialEq)]
pub struct DaemonHostCameraCatalogResult {
    pub device_id: DeviceId,
    pub session_id: String,
    pub generation: u64,
    pub catalog: HostCameraCatalog,
}

impl DaemonRuntimeService {
    pub async fn describe_camera(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<CameraDescriptionResult> {
        self.change(device_id, owner, |access| async move { self.toolbox.describe_camera(&access).await }).await
    }

    pub async fn list_host_cameras(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<DaemonHostCameraCatalogResult> {
        self.change(device_id, owner, |access| async move {
            Ok(DaemonHostCameraCatalogResult {
                catalog: self.toolbox.list_host_cameras(&access).await?,
                device_id: access.device_id().clone(),
                session_id: access.session_id().to_owned(),
                generation: access.generation(),
            })
        })
        .await
    }

    pub async fn set_camera_source_using(
        &self,
        access: &DeviceSessionAccess,
        selection: &CameraSourceSelection,
    ) -> TrailResult<CameraMutationResult> {
        self.toolbox.set_camera_source(selection, access).await
    }

    pub async fn clear_camera_using(&self, access: &DeviceSessionAccess) -> TrailResult<CameraMutationResult> {
        self.toolbox.clear_camera(access).await
    }

    pub async fn clear_camera_keeping_selection_using(
        &self,
        access: &DeviceSessionAccess,
    ) -> TrailResult<CameraMutationResult> {
        self.toolbox.clear_camera_keeping_selection(access).await
    }

    pub async fn camera_runtime_health_using(
        &self,
        access: &DeviceSessionAccess,
    ) -> TrailResult<CameraRuntimeHealthResult> {
        self.toolbox.camera_runtime_health(access).await
    }

    /// The active Camera producer's health changes on the device (no device I/O per event).
    pub async fn observe_camera_health_changes_using(
        &self,
        access: &DeviceSessionAccess,
    ) -> TrailResult<EventStream<CameraRuntimeHealthResult>> {
        self.toolbox.observe_camera_health_changes(access).await
    }

    pub async fn restart_camera_runtime_using(
        &self,
        access: &DeviceSessionAccess,
    ) -> TrailResult<CameraMutationResult> {
        self.toolbox.restart_camera_runtime(access).await
    }

    pub async fn release_camera_runtime_using(
        &self,
        access: &DeviceSessionAccess,
    ) -> TrailResult<CameraMutationResult> {
        self.toolbox.release_camera_runtime(access).await
    }

    pub async fn confirm_camera_active_using(
        &self,
        access: &DeviceSessionAccess,
    ) -> TrailResult<CameraActivationConfirmationResult> {
        self.toolbox.confirm_camera_active(access).await
    }

    pub async fn capture_camera_preview(
        &self,
        device_id: &DeviceId,
        request: &CameraPreviewRequest,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<CameraPreviewResult> {
        self.change(device_id, owner, |access| async move { self.toolbox.camera_preview(request, &access).await }).await
    }

    pub async fn read_camera_codes(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<CameraCodesResult> {
        self.change(device_id, owner, |access| async move { self.toolbox.read_camera_codes(&access).await }).await
    }
}
