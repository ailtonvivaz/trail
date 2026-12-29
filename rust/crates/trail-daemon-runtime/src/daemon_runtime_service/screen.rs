//! The screen of a device: its geometry, captures, what is on it, input, and its shell.

use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{DeviceId, TrailErrorCode, TrailResult};
use trail_daemon_services::{
    DaemonDeviceFrameResolution, DaemonDeviceFrameStore, DaemonDeviceModelResolution, DaemonDeviceModelStore,
    DeviceFrameSession, DeviceModelSession,
};
use trail_device::DeviceFoldState;
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    ActionReceipt, DeviceFrameSnapshot, InputActionRequest, PerceptionRequest, PerceptionSnapshot, ScreenCapture,
    ScreenGeometry, ScreenInfo, ScrollRequest, ScrollResult, SessionOwnerRequest, SynchronizationResult,
    SynchronizationWaitRequest,
};
use trail_session::DeviceSessionAccess;
use trail_stream::ScreenStream;

use super::DaemonRuntimeService;

static FRAME_LOG: Logger = Logger::new(Area::Daemon, "device-frame");

/// The Session a frame is resolved through.
struct FrameSession(DeviceSessionAccess);

#[async_trait]
impl DeviceFrameSession for FrameSession {
    fn device_id(&self) -> DeviceId {
        self.0.device_id().clone()
    }

    fn session_id(&self) -> String {
        self.0.session_id().to_owned()
    }

    fn generation(&self) -> u64 {
        self.0.generation()
    }

    async fn screen_geometry(&self) -> TrailResult<ScreenGeometry> {
        Ok(self.0.screen_geometry().await?.geometry)
    }

    async fn resolve_device_frame(&self) -> TrailResult<Option<DeviceFrameSnapshot>> {
        self.0.resolve_device_frame().await
    }
}

/// The Session a 3D model is resolved through.
struct ModelSession(DeviceSessionAccess);

#[async_trait]
impl DeviceModelSession for ModelSession {
    fn device_id(&self) -> DeviceId {
        self.0.device_id().clone()
    }

    async fn fold_state(&self) -> TrailResult<DeviceFoldState> {
        Ok(self.0.fold_state().await?.state)
    }
}

impl DaemonRuntimeService {
    /// The screen of a Session this daemon already has, watched without changing it
    /// (`RuntimeCoordinator::watch_screen_stream`): waits for one, opens none.
    pub async fn watch_screen_stream(&self, device_id: &DeviceId) -> TrailResult<ScreenStream> {
        self.runtime.watch_screen_stream(device_id).await
    }

    pub async fn get_screen_info(&self, device_id: &DeviceId, owner: &SessionOwnerRequest) -> TrailResult<ScreenInfo> {
        self.read(device_id, owner, |access| async move { access.screen_geometry().await }).await
    }

    pub async fn capture_screenshot(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ScreenCapture> {
        self.read(device_id, owner, |access| async move { access.capture_screenshot().await }).await
    }

    /// Resolves the provider-neutral physical frame through one finite Runtime Session. The cache
    /// may reuse a descriptor within the same generation, but it never opens a second Runtime.
    pub async fn resolve_device_frame(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        cache: &DaemonDeviceFrameStore,
    ) -> TrailResult<DaemonDeviceFrameResolution> {
        let live = self
            .change(device_id, owner, |access| async move { cache.resolve(Arc::new(FrameSession(access))).await })
            .await;
        let error = match live {
            Err(error) if error.code != TrailErrorCode::Cancelled => error,
            settled => return settled,
        };
        // A stopped, booting or not-yet-ready device still has its physical shell: clients never
        // show a bare screen while the live, rotated frame is unavailable.
        FRAME_LOG.debug(
            "Live device frame unavailable; trying the shell frame",
            &[("device", LogValue::public(device_id.clone())), ("cause", LogValue::error(&error))],
        );
        match self.published_shell(device_id, cache).await {
            Ok(Some(shell)) => return Ok(shell),
            Ok(None) => {}
            Err(cause) => FRAME_LOG.debug(
                "Shell frame fallback failed",
                &[("device", LogValue::public(device_id.clone())), ("cause", LogValue::error(&cause))],
            ),
        }
        Err(error)
    }

    /// The 3D model of a foldable device. It follows the device's hardware (an Android fold's AVD
    /// device), as the clients pick it.
    pub async fn resolve_device_model(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        store: &DaemonDeviceModelStore,
    ) -> TrailResult<DaemonDeviceModelResolution> {
        let listed = self.runtime.discover_devices().await.devices;
        let hardware_model =
            listed.into_iter().find(|device| device.device_id == *device_id).and_then(|device| device.hardware_model);
        let hardware_model = hardware_model.as_deref();
        self.change(
            device_id,
            owner,
            |access| async move { store.resolve(&ModelSession(access), hardware_model).await },
        )
        .await
    }

    async fn published_shell(
        &self,
        device_id: &DeviceId,
        cache: &DaemonDeviceFrameStore,
    ) -> TrailResult<Option<DaemonDeviceFrameResolution>> {
        let Some(shell) = self.runtime.resolve_shell_frame(device_id).await? else { return Ok(None) };
        cache.publish_shell(&shell, device_id, self.clock.now()).map(Some)
    }

    pub async fn capture_perception_snapshot(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        request: Option<PerceptionRequest>,
    ) -> TrailResult<PerceptionSnapshot> {
        self.read(device_id, owner, |access| {
            let request = request.clone();
            async move { access.capture_perception_snapshot(request).await }
        })
        .await
    }

    pub async fn full_page_screenshot(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        request: ScrollRequest,
        cancelled: std::sync::Arc<std::sync::atomic::AtomicBool>,
        progress: std::sync::Arc<dyn Fn(u32) + Send + Sync>,
    ) -> TrailResult<trail_session::FullPageScreenshot> {
        self.change(device_id, owner, |access| {
            let request = request.clone();
            let cancelled = cancelled.clone();
            let progress = progress.clone();
            async move { access.full_page_with_progress(request, &cancelled, &*progress).await }
        })
        .await
    }

    pub async fn scroll(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        request: ScrollRequest,
    ) -> TrailResult<ScrollResult> {
        self.change(device_id, owner, |access| {
            let request = request.clone();
            async move { access.scroll(request).await }
        })
        .await
    }

    pub async fn perform_input(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        request: InputActionRequest,
    ) -> TrailResult<ActionReceipt> {
        self.change(device_id, owner, |access| {
            let request = request.clone();
            async move { access.perform_input(request).await }
        })
        .await
    }

    pub async fn wait_for_synchronization(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        request: SynchronizationWaitRequest,
    ) -> TrailResult<SynchronizationResult> {
        let request = &request;
        self.read(device_id, owner, |access| async move { access.wait_for_synchronization(request).await }).await
    }
}
