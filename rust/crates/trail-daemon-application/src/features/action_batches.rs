//! Action batches: an agent's ordered list of tool calls, each run through this daemon's path for
//! that call.

use std::sync::{Arc, Weak};

use async_trait::async_trait;
use trail_application::ApplicationOperationReceipt;
use trail_base::{DeviceId, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_runtime::DaemonApplicationOperation;
use trail_daemon_services::{DaemonActionBatchController, DaemonActionBatchEntry};
use trail_runtime::{
    ActionReceipt, InputActionRequest, ScrollRequest, ScrollResult, SessionOwnerRequest, SynchronizationResult,
    SynchronizationWaitRequest,
};
use trail_session::{ActionPlan, ActionPlanApplicationOperation, ActionPlanResult, ActionStepPerformer, SecretMask};

use crate::{DaemonApplication, DaemonFeature};

pub(crate) struct ActionBatches {
    controller: DaemonActionBatchController,
}

impl ActionBatches {
    pub(crate) fn new(clock: SharedClock) -> Self {
        Self { controller: DaemonActionBatchController::new(clock) }
    }

    /// Runs a checked batch. On a physical device, erasing app data needs this call's
    /// confirmation, checked before the first step.
    pub(crate) async fn run(
        &self,
        application: Weak<DaemonApplication>,
        batch_id: &str,
        device_id: &DeviceId,
        owner: SessionOwnerRequest,
        plan: ActionPlan,
        mask: SecretMask,
    ) -> TrailResult<ActionPlanResult> {
        let performer = DaemonActionBatchPerformer { application, device_id: device_id.clone(), owner };
        // Fail closed: without the device's descriptor Trail cannot tell a physical device apart.
        let Some(device) = performer.application()?.runtime().known_device(device_id).await else {
            return Err(TrailError::new(TrailErrorCode::DeviceNotFound, "The device is not known to Trail."));
        };
        plan.require_erasure_confirmation(&device, "batch", None)?;
        self.controller.run(batch_id, device_id, plan, mask, Arc::new(performer)).await
    }

    pub(crate) fn read(&self, batch_id: &str) -> TrailResult<DaemonActionBatchEntry> {
        self.controller.read(batch_id)
    }

    pub(crate) async fn cancel(&self, batch_id: &str) -> TrailResult<DaemonActionBatchEntry> {
        self.controller.cancel(batch_id).await
    }
}

#[async_trait]
impl DaemonFeature for ActionBatches {
    fn blocks_retirement(&self) -> bool {
        self.controller.has_running_batches()
    }

    /// A cancelled batch still records its verdict before its Session closes.
    async fn shutdown(&self) {
        self.controller.shutdown().await;
    }
}

struct DaemonActionBatchPerformer {
    application: Weak<DaemonApplication>,
    device_id: DeviceId,
    owner: SessionOwnerRequest,
}

impl DaemonActionBatchPerformer {
    fn application(&self) -> TrailResult<Arc<DaemonApplication>> {
        self.application.upgrade().ok_or_else(|| {
            TrailError::new(TrailErrorCode::DaemonUnavailable, "The daemon is draining or stopped.").retryable(true)
        })
    }

    fn owner(&self, operation: &str) -> TrailResult<SessionOwnerRequest> {
        SessionOwnerRequest::new(
            self.owner.client_kind,
            self.owner.client_instance_id.as_str(),
            format!("batch.{operation}"),
            self.owner.correlation_id.as_str(),
            self.owner.client_name.as_deref(),
        )
    }
}

#[async_trait]
impl ActionStepPerformer for DaemonActionBatchPerformer {
    async fn perform_input(&self, request: InputActionRequest) -> TrailResult<ActionReceipt> {
        let owner = self.owner(&format!("input.{}", request.action.summary().kind.as_str()))?;
        self.application()?.perform_input(&self.device_id, &owner, request).await
    }

    async fn wait_for_synchronization(
        &self,
        request: &SynchronizationWaitRequest,
    ) -> TrailResult<SynchronizationResult> {
        let owner = self.owner(&format!("synchronization.{}", request.policy.mode.as_str()))?;
        self.application()?.wait_for_synchronization(&self.device_id, &owner, request.clone()).await
    }

    async fn scroll(&self, request: ScrollRequest) -> TrailResult<ScrollResult> {
        let owner = self.owner("scroll")?;
        self.application()?.scroll(&self.device_id, &owner, request).await
    }

    async fn perform_notification(
        &self,
        operation: &trail_application::NotificationOperation,
    ) -> TrailResult<Option<bool>> {
        let owner = self.owner("notifications")?;
        self.application()?.perform_notification(&self.device_id, operation.clone(), &owner).await
    }

    async fn perform_application_operation(
        &self,
        operation: &ActionPlanApplicationOperation,
    ) -> TrailResult<ApplicationOperationReceipt> {
        use ActionPlanApplicationOperation as Step;
        let operation = match operation.clone() {
            Step::Launch(application, options) => DaemonApplicationOperation::Launch(application, options),
            Step::Activate(application) => DaemonApplicationOperation::Activate(application),
            Step::Terminate(application) => DaemonApplicationOperation::Terminate(application),
            Step::Uninstall(application) => DaemonApplicationOperation::Uninstall(application),
            Step::Reset(application) => DaemonApplicationOperation::Reset(application),
            Step::ClearData(application) => DaemonApplicationOperation::ClearData(application),
            Step::OpenUrl(url) => DaemonApplicationOperation::OpenUrl(url),
        };
        let owner = self.owner("application")?;
        self.application()?.perform_application_operation(&self.device_id, &operation, &owner).await
    }
}
