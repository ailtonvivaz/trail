//! The screen of a device, what is on it, input, waits, and its shell.

use std::sync::PoisonError;

use trail_base::{DeviceId, EventStream, OnDrop, TrailResult};
use trail_daemon_services::{
    DaemonDeviceFrameAsset, DaemonDeviceFrameResolution, DaemonDeviceModelChunk, DaemonDeviceModelResolution,
};
use trail_device::{DeviceShellFrameDiagnosis, DeviceShellFrameRepairResult};
use trail_runtime::{
    ActionReceipt, ApplicationTarget, InputAction, InputActionRequest, PerceptionRequest, PerceptionSnapshot,
    ScreenCapture, ScreenInfo, ScrollRequest, ScrollResult, SessionOwnerRequest, SynchronizationResult,
    SynchronizationWaitRequest,
};

use super::DaemonApplication;

impl DaemonApplication {
    pub async fn get_screen_info(&self, device_id: &DeviceId, owner: &SessionOwnerRequest) -> TrailResult<ScreenInfo> {
        self.require_admission()?;
        self.runtime.get_screen_info(device_id, owner).await
    }

    pub async fn capture_screenshot(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ScreenCapture> {
        self.require_admission()?;
        self.runtime.capture_screenshot(device_id, owner).await
    }

    pub async fn resolve_device_frame(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<DaemonDeviceFrameResolution> {
        self.require_admission()?;
        self.runtime.resolve_device_frame(device_id, owner, &self.device_frames).await
    }

    /// The `deviceArt` topic's value: hardware profiles whose shell art is downloaded, sorted.
    pub async fn downloaded_device_art(&self) -> Vec<String> {
        self.runtime.downloaded_shell_art().await
    }

    /// Yields after each shell art download lands. A frame that failed for lack of art was never
    /// cached (`DaemonDeviceFrameStore` keeps successes only), so the client's next request finds
    /// it.
    pub fn device_art_changes(&self) -> EventStream<()> {
        self.runtime.shell_art_changes()
    }

    pub async fn diagnose_device_frame(&self, device_id: &DeviceId) -> TrailResult<DeviceShellFrameDiagnosis> {
        self.require_admission()?;
        self.runtime.diagnose_device_frame(device_id).await
    }

    /// Repairs serialize per device: two confirmed repairs of one AVD never interleave.
    pub async fn repair_device_frame(
        &self,
        device_id: &DeviceId,
        confirmed: bool,
    ) -> TrailResult<DeviceShellFrameRepairResult> {
        self.require_admission()?;
        let finished = self.frame_repair_signal.clone();
        let _finished = OnDrop::new(move || finished.notify_all());
        let turns = self
            .frame_repairs
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .entry(device_id.clone())
            .or_default()
            .clone();
        let result = {
            let _turn = turns.lock().await;
            self.runtime.repair_device_frame(device_id, confirmed, &self.device_frames).await
        };
        // The last repair asked for this device leaves no entry behind: only the map and this call
        // hold its turns.
        let mut repairs = self.frame_repairs.lock().unwrap_or_else(PoisonError::into_inner);
        if std::sync::Arc::strong_count(&turns) == 2 {
            repairs.remove(device_id);
        }
        result
    }

    /// This is intentionally cache-only: it does not resolve a selector or touch the Runtime.
    pub fn read_device_frame_asset(
        &self,
        device_id: &DeviceId,
        revision: &str,
        sha256: &str,
    ) -> TrailResult<DaemonDeviceFrameAsset> {
        self.require_admission()?;
        self.device_frames.read_asset(device_id, revision, sha256)
    }

    pub async fn resolve_device_model(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<DaemonDeviceModelResolution> {
        self.require_admission()?;
        self.runtime.resolve_device_model(device_id, owner, &self.device_models).await
    }

    /// Cache-only like the frame assets: reads the file the store resolved, never the Runtime.
    pub fn read_device_model_chunk(
        &self,
        device_id: &DeviceId,
        sha256: &str,
        offset: i64,
        length: i64,
    ) -> TrailResult<DaemonDeviceModelChunk> {
        self.require_admission()?;
        self.device_models.read_chunk(device_id, sha256, offset, length)
    }

    pub async fn capture_perception_snapshot(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        request: Option<PerceptionRequest>,
    ) -> TrailResult<PerceptionSnapshot> {
        self.require_admission()?;
        self.runtime.capture_perception_snapshot(device_id, owner, request).await
    }

    pub async fn full_page_screenshot(
        &self,
        device_id: DeviceId,
        owner: SessionOwnerRequest,
        request: ScrollRequest,
    ) -> TrailResult<trail_session::FullPageScreenshot> {
        let work = self.admit_work()?;
        // Keep the change lease through the last in-flight gesture even when a disconnect drops the handler.
        let cancelled = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let cancellation = cancelled.clone();
        let guard = OnDrop::new(move || cancellation.store(true, std::sync::atomic::Ordering::Release));
        let runtime = self.runtime.clone();
        let captures = self.captures.clone();
        captures.scan_started(&device_id)?;
        let finished = captures.clone();
        let device = device_id.clone();
        let done = OnDrop::new(move || finished.scan_progress(&device, None));
        let device = device_id.clone();
        let progress = std::sync::Arc::new(move |pages| captures.scan_progress(&device, Some(pages)));
        let result = trail_base::run_to_completion(async move {
            let _done = done;
            let _work = work;
            runtime.full_page_screenshot(&device_id, &owner, request, cancelled, progress).await
        })
        .await;
        guard.disarm();
        result
    }

    pub async fn scroll(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        request: ScrollRequest,
    ) -> TrailResult<ScrollResult> {
        self.require_admission()?;
        let application = request.application_id.clone();
        let scope = || self.runtime.application_scope(application, device_id, owner);
        self.crashes.guard(device_id, scope, false, self.runtime.scroll(device_id, owner, request)).await
    }

    pub async fn perform_input(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        request: InputActionRequest,
    ) -> TrailResult<ActionReceipt> {
        let _work = self.admit_work()?;
        let application = target_application(&request);
        let scope = || self.runtime.application_scope(application, device_id, owner);
        self.crashes.guard(device_id, scope, false, self.runtime.perform_input(device_id, owner, request)).await
    }

    pub async fn wait_for_synchronization(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        request: SynchronizationWaitRequest,
    ) -> TrailResult<SynchronizationResult> {
        let _work = self.admit_work()?;
        let application = request.application_id.clone();
        let scope = || self.runtime.application_scope(application, device_id, owner);
        let wait = self.runtime.wait_for_synchronization(device_id, owner, request);
        self.crashes.guard(device_id, scope, false, wait).await
    }
}

/// The application an input names, else the one its completion waits on.
fn target_application(request: &InputActionRequest) -> Option<String> {
    if let InputAction::Element(action) = &request.action
        && let ApplicationTarget::Identifier(application) = action.application()
    {
        return Some(application.clone());
    }
    request.completion.application_id.clone()
}
