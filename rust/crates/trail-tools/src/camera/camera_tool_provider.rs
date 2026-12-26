use crate::camera::{
    CameraActivationConfirmationPayload, CameraCapabilityDescription, CameraCodesPayload, CameraMutationPayload,
    CameraPreviewPayload, CameraPreviewRequest, CameraRuntimeHealthPayload, CameraSourceSelection, HostCameraCatalog,
};
use crate::toolbox::{ToolProvider, ToolSessionContext};
use async_trait::async_trait;
use trail_base::{EventStream, TrailError, TrailErrorCode, TrailResult};

#[async_trait]
pub trait CameraToolProvider: ToolProvider {
    async fn list_host_cameras(&self, _context: &ToolSessionContext) -> TrailResult<HostCameraCatalog> {
        Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "The Camera provider does not expose a host Camera catalog.",
        )
        .detail("providerId", self.provider_id())
        .detail("operation", "host-cameras"))
    }

    async fn describe_camera(&self, context: &ToolSessionContext) -> TrailResult<CameraCapabilityDescription>;

    async fn set_camera_source(
        &self,
        selection: &CameraSourceSelection,
        context: &ToolSessionContext,
    ) -> TrailResult<CameraMutationPayload>;

    async fn clear_camera(&self, context: &ToolSessionContext) -> TrailResult<CameraMutationPayload>;

    /// Turns the Camera off for a cleanup the person did not ask for (daemon shutdown, a Session
    /// retiring), keeping their chosen source so a later daemon can restore it. A platform that
    /// keeps no choice of its own clears as usual.
    async fn clear_camera_keeping_selection(&self, context: &ToolSessionContext) -> TrailResult<CameraMutationPayload> {
        self.clear_camera(context).await
    }

    async fn camera_runtime_health(&self, context: &ToolSessionContext) -> TrailResult<CameraRuntimeHealthPayload>;

    async fn restart_camera_runtime(&self, context: &ToolSessionContext) -> TrailResult<CameraMutationPayload>;

    async fn release_camera_runtime(&self, context: &ToolSessionContext) -> TrailResult<CameraMutationPayload>;

    async fn confirm_camera_active(
        &self,
        context: &ToolSessionContext,
    ) -> TrailResult<CameraActivationConfirmationPayload>;

    async fn camera_preview(
        &self,
        request: &CameraPreviewRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<CameraPreviewPayload>;

    async fn read_camera_codes(&self, context: &ToolSessionContext) -> TrailResult<CameraCodesPayload>;
}

/// A Camera provider whose host-side producer tells when its health changed on its own (a Mac
/// camera unplugged, a capture session that failed or stopped, a video that can no longer be
/// decoded), so the `camera` topic follows a producer that dies between operations without reading
/// the device on a timer.
///
/// Optional: a provider without it (Android, whose Camera source lives inside the emulator and has
/// no host-side producer) leaves the topic to its lifecycle operations and to each observer's first
/// read.
#[async_trait]
pub trait CameraHealthChangeObserving: CameraToolProvider {
    /// The producer's health each time it may have changed on its own, until the stream is
    /// dropped, which releases whatever the provider holds for it. Each element is what a health
    /// read would report, built without a device round trip (no guest hook probe) and without
    /// taking a Camera lifecycle slot. Equal elements may repeat.
    async fn camera_health_changes(
        &self,
        context: &ToolSessionContext,
    ) -> TrailResult<EventStream<CameraRuntimeHealthPayload>>;
}
