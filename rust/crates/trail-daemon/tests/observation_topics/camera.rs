//! The Camera topics.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{Capabilities, CapabilityRequest, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_tools::{
    CameraActivationConfirmationPayload, CameraCapabilityDescription, CameraCodesPayload, CameraMutationOperation,
    CameraMutationPayload, CameraPreviewPayload, CameraPreviewRequest, CameraRuntimeHealthPayload,
    CameraRuntimeSnapshot, CameraRuntimeState, CameraSource, CameraSourceFit, CameraSourceKind, CameraSourceSelection,
    CameraToolProvider, CameraTransactionDisposition, CameraTransactionReport, Capabilities, CapabilityRequest,
    ToolCapabilityAvailability, ToolProvider, ToolSessionContext,
};

use crate::support::{Daemon, owner};

/// A Camera kept in memory, as far as a wire test needs one.
pub struct CameraTools(Mutex<CameraRuntimeSnapshot>);

impl Default for CameraTools {
    fn default() -> Self {
        Self(Mutex::new(CameraRuntimeSnapshot::new(CameraRuntimeState::Off)))
    }
}

impl CameraTools {
    fn current(&self) -> CameraRuntimeSnapshot {
        self.0.lock().unwrap().clone()
    }

    fn change(&self, operation: CameraMutationOperation, next: CameraRuntimeSnapshot) -> CameraMutationPayload {
        let previous = std::mem::replace(&mut *self.0.lock().unwrap(), next.clone());
        CameraMutationPayload {
            report: CameraTransactionReport {
                operation,
                disposition: CameraTransactionDisposition::Committed,
                previous,
                current: next,
                failure: None,
                rollback_failure: None,
            },
        }
    }
}

impl Capabilities for CameraTools {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn CameraToolProvider>(|| self.clone());
    }
}

#[async_trait]
impl ToolProvider for CameraTools {
    fn provider_id(&self) -> &str {
        "camera-test-tools"
    }

    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosSimulator
    }

    async fn capabilities(&self, _context: &ToolSessionContext) -> TrailResult<Vec<ToolCapabilityAvailability>> {
        Ok(Vec::new())
    }
}

#[async_trait]
impl CameraToolProvider for CameraTools {
    async fn describe_camera(&self, _context: &ToolSessionContext) -> TrailResult<CameraCapabilityDescription> {
        Err(unused())
    }

    async fn set_camera_source(
        &self,
        selection: &CameraSourceSelection,
        _context: &ToolSessionContext,
    ) -> TrailResult<CameraMutationPayload> {
        let mut next = CameraRuntimeSnapshot::new(CameraRuntimeState::Pending);
        next.pending_source = Some(selection.source.clone());
        next.application_id = Some(selection.application_id.clone());
        Ok(self.change(CameraMutationOperation::SetSource, next))
    }

    async fn clear_camera(&self, _context: &ToolSessionContext) -> TrailResult<CameraMutationPayload> {
        Ok(self.change(CameraMutationOperation::Clear, CameraRuntimeSnapshot::new(CameraRuntimeState::Off)))
    }

    async fn camera_runtime_health(&self, _context: &ToolSessionContext) -> TrailResult<CameraRuntimeHealthPayload> {
        let runtime = self.current();
        Ok(CameraRuntimeHealthPayload { healthy: runtime.state != CameraRuntimeState::Failed, runtime })
    }

    async fn restart_camera_runtime(&self, _context: &ToolSessionContext) -> TrailResult<CameraMutationPayload> {
        let mut next = self.current();
        next.state = CameraRuntimeState::Active;
        next.active_source = next.pending_source.take().or(next.active_source);
        Ok(self.change(CameraMutationOperation::RestartRuntime, next))
    }

    async fn release_camera_runtime(&self, _context: &ToolSessionContext) -> TrailResult<CameraMutationPayload> {
        let mut next = self.current();
        next.state = CameraRuntimeState::Pending;
        next.pending_source = next.active_source.take().or(next.pending_source);
        Ok(self.change(CameraMutationOperation::ReleaseRuntime, next))
    }

    async fn confirm_camera_active(
        &self,
        _context: &ToolSessionContext,
    ) -> TrailResult<CameraActivationConfirmationPayload> {
        let mut runtime = self.current();
        runtime.state = CameraRuntimeState::Active;
        runtime.active_source = runtime.pending_source.take().or(runtime.active_source);
        *self.0.lock().unwrap() = runtime.clone();
        Ok(CameraActivationConfirmationPayload { confirmed: true, runtime })
    }

    async fn camera_preview(
        &self,
        _request: &CameraPreviewRequest,
        _context: &ToolSessionContext,
    ) -> TrailResult<CameraPreviewPayload> {
        Err(unused())
    }

    async fn read_camera_codes(&self, _context: &ToolSessionContext) -> TrailResult<CameraCodesPayload> {
        Err(unused())
    }
}

fn unused() -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "This test Camera has no preview.")
}

#[tokio::test(start_paused = true)]
async fn a_new_observer_reads_the_camera_once_and_follows_what_operations_leave() {
    let daemon = Daemon::with_tools(Arc::new(CameraTools::default()));
    let mut camera = daemon.subscribe(daemon.of_device("camera")).await.unwrap();
    let first = camera.next().await;
    assert_eq!(first["state"], "available");
    assert_eq!(first["data"]["runtime"]["state"], "off");
    camera.assert_quiet(Duration::from_secs(120)).await;

    let source = CameraSource::new(
        CameraSourceKind::Video,
        Some("/Users/dev/clip.mov".into()),
        None,
        CameraSourceFit::Cover,
        None,
    )
    .unwrap();
    let selection = CameraSourceSelection::new(source, "com.example.app").unwrap();
    daemon.application.set_camera_source(&daemon.device_id, selection, owner()).await.unwrap();
    assert_eq!(camera.next().await["data"]["runtime"]["state"], "pending");

    daemon.application.clear_camera(&daemon.device_id, owner()).await.unwrap();
    assert_eq!(camera.next().await["data"]["runtime"]["state"], "off");
}

#[tokio::test(start_paused = true)]
async fn a_device_without_a_camera_is_an_unavailable_reading_and_the_topic_refuses_parameters() {
    let daemon = Daemon::new();
    let mut camera = daemon.subscribe(daemon.of_device("camera")).await.unwrap();
    let first = camera.next().await;
    assert_eq!(first["state"], "unavailable");
    assert_eq!(first["error"]["code"], "capability_unavailable");

    for topic in ["camera", "hostCameras"] {
        let (_, _, field) = daemon.refusal(daemon.of_device_with(topic, &[("runId", "1")])).await;
        assert_eq!(field.as_deref(), Some("params.runId"), "{topic}");
    }
}
