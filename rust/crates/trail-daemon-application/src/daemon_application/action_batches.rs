//! Action batches.

use trail_base::{DeviceId, TrailResult};
use trail_daemon_services::DaemonActionBatchEntry;
use trail_runtime::SessionOwnerRequest;
use trail_session::{ActionPlan, ActionPlanResult, SecretMask};

use super::DaemonApplication;

impl DaemonApplication {
    pub async fn run_action_batch(
        &self,
        batch_id: &str,
        device_id: &DeviceId,
        owner: SessionOwnerRequest,
        plan: ActionPlan,
        mask: SecretMask,
    ) -> TrailResult<ActionPlanResult> {
        let _work = self.admit_work()?;
        self.action_batches.run(self.me.clone(), batch_id, device_id, owner, plan, mask).await
    }

    pub fn read_action_batch(&self, batch_id: &str) -> TrailResult<DaemonActionBatchEntry> {
        self.action_batches.read(batch_id)
    }

    pub async fn cancel_action_batch(&self, batch_id: &str) -> TrailResult<DaemonActionBatchEntry> {
        self.action_batches.cancel(batch_id).await
    }
}
