//! A Session runs a plan's steps with the same calls its single operations make.

use async_trait::async_trait;
use trail_application::ApplicationOperationReceipt;
use trail_base::TrailResult;
use trail_runtime::{
    ActionReceipt, InputActionRequest, ScrollRequest, ScrollResult, SynchronizationResult, SynchronizationWaitRequest,
};

use super::action_plan::{ActionPlanApplicationOperation, ActionStepPerformer};
use crate::DeviceSessionAccess;

#[async_trait]
impl ActionStepPerformer for DeviceSessionAccess {
    async fn perform_input(&self, request: InputActionRequest) -> TrailResult<ActionReceipt> {
        DeviceSessionAccess::perform_input(self, request).await
    }

    async fn wait_for_synchronization(
        &self,
        request: &SynchronizationWaitRequest,
    ) -> TrailResult<SynchronizationResult> {
        DeviceSessionAccess::wait_for_synchronization(self, request).await
    }

    async fn scroll(&self, request: ScrollRequest) -> TrailResult<ScrollResult> {
        DeviceSessionAccess::scroll(self, request).await
    }

    async fn perform_notification(
        &self,
        operation: &trail_application::NotificationOperation,
    ) -> TrailResult<Option<bool>> {
        DeviceSessionAccess::perform_notification(self, operation.clone()).await
    }

    async fn perform_application_operation(
        &self,
        operation: &ActionPlanApplicationOperation,
    ) -> TrailResult<ApplicationOperationReceipt> {
        match operation {
            ActionPlanApplicationOperation::Launch(application_id, options) => {
                self.launch_application(application_id.as_deref(), options.clone()).await
            }
            ActionPlanApplicationOperation::Activate(application_id) => {
                self.activate_application(application_id.as_deref()).await
            }
            ActionPlanApplicationOperation::Terminate(application_id) => {
                self.terminate_application(application_id.as_deref()).await
            }
            ActionPlanApplicationOperation::Uninstall(application_id) => {
                self.uninstall_application(application_id).await
            }
            ActionPlanApplicationOperation::Reset(application_id) => {
                self.reset_application(application_id.as_deref()).await
            }
            ActionPlanApplicationOperation::ClearData(application_id) => {
                self.clear_application_data(application_id.as_deref()).await
            }
            ActionPlanApplicationOperation::OpenUrl(url) => self.open_url(url).await,
        }
    }
}
