//! The Camera lifecycle over the wire.

use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_base::{Capabilities, CapabilityRequest, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_session::testing::FakeSessionStage;
use trail_tools::{
    CameraActivationConfirmationPayload, CameraCapabilityDescription, CameraCodesPayload, CameraMutationOperation,
    CameraMutationPayload, CameraPreviewPayload, CameraPreviewRequest, CameraRuntimeHealthPayload,
    CameraRuntimeSnapshot, CameraRuntimeState, CameraSourceSelection, CameraToolProvider, CameraTransactionDisposition,
    CameraTransactionReport, ToolCapabilityAvailability, ToolProvider, ToolSessionContext,
};

use crate::support::{Daemon, client};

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

#[tokio::test]
async fn a_source_that_is_not_a_camera_source_never_reaches_the_device() {
    let daemon = Daemon::with_tools(Arc::new(CameraTools::default()));
    let source = json!({ "kind": "video", "fit": "contain" });
    let body = client(json!({ "applicationId": "com.example.app", "source": source }));
    let refused = daemon.refusal("setCameraSource", &body).await;

    assert_eq!(refused.code, TrailErrorCode::InvalidArgument);
    assert_eq!(refused.detail_value("field"), Some("path"));
    assert_eq!(daemon.count(FakeSessionStage::Create), 0);
}

#[tokio::test]
async fn a_source_is_set_confirmed_released_restarted_and_cleared() {
    let daemon = Daemon::with_tools(Arc::new(CameraTools::default()));
    let source = json!({ "kind": "video", "path": "/Users/dev/clip.mov", "fit": "cover" });
    let body = client(json!({ "applicationId": "com.example.app", "source": source }));
    let set = daemon.json("setCameraSource", &body).await;
    assert_eq!(set["report"]["operation"], "set_source");
    assert_eq!(set["report"]["current"]["state"], "pending");
    assert_eq!(set["report"]["current"]["pendingSource"]["mirror"], Value::Bool(false));

    let request = client(json!({}));
    let confirmed = daemon.json("confirmCameraActive", &request).await;
    assert_eq!(confirmed["confirmed"], true);
    assert_eq!(confirmed["sessionId"], set["sessionId"]);
    let health = daemon.json("getCameraRuntimeHealth", &request).await;
    assert_eq!(health["healthy"], true);
    assert_eq!(health["runtime"]["state"], "active");

    let released = daemon.json("releaseCameraRuntime", &request).await;
    assert_eq!(released["report"]["current"]["state"], "pending");
    let restarted = daemon.json("restartCameraRuntime", &request).await;
    assert_eq!(restarted["report"]["current"]["state"], "active");
    let cleared = daemon.json("clearCamera", &request).await;
    assert_eq!(cleared["report"]["current"]["state"], "off");
    daemon.assert_idle();
}
