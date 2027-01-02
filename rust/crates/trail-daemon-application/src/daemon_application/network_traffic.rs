//! Capturing an app's network traffic on a device, and shaping it.

use std::sync::Arc;

use trail_base::{DeviceId, EventStream, TrailResult};
use trail_network::{
    NetworkBodyReference, NetworkCondition, NetworkConditionState, NetworkEvent, NetworkTrafficStartRequest,
    NetworkTrafficState,
};
use trail_runtime::SessionOwnerRequest;

use super::DaemonApplication;
use crate::DaemonNetworkTrafficController;
use crate::features::network_traffic::ConditionAction;

impl DaemonApplication {
    pub fn network_traffic_controller(&self) -> &Arc<DaemonNetworkTrafficController> {
        &self.network_traffic.controller
    }

    pub async fn start_network_traffic(
        &self,
        device_id: &DeviceId,
        request: NetworkTrafficStartRequest,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<NetworkTrafficState> {
        let _work = self.admit_work()?;
        self.network_traffic.controller.start(device_id, request, owner).await
    }

    pub async fn network_traffic_state(&self, device_id: &DeviceId) -> TrailResult<NetworkTrafficState> {
        self.require_admission()?;
        self.network_traffic.controller.state(device_id).await
    }

    pub async fn stop_network_traffic(&self, device_id: &DeviceId) -> TrailResult<NetworkTrafficState> {
        self.require_admission()?;
        self.network_traffic.controller.stop(device_id).await
    }

    /// Signals when the device's network traffic state changes.
    pub fn network_traffic_changes(&self, device_id: &DeviceId) -> EventStream<()> {
        self.network_traffic.controller.changes(device_id)
    }

    pub async fn read_network_body(&self, traffic_id: &str, reference: NetworkBodyReference) -> TrailResult<Vec<u8>> {
        self.require_admission()?;
        self.network_traffic.controller.read_body(traffic_id, reference).await
    }

    pub async fn export_network_har(&self, traffic_id: &str) -> TrailResult<Vec<u8>> {
        self.require_admission()?;
        self.network_traffic.controller.export_har(traffic_id).await
    }

    pub async fn read_network_event_backfill(&self, traffic_id: &str, limit: i64) -> TrailResult<Vec<NetworkEvent>> {
        self.require_admission()?;
        self.network_traffic.controller.backfill(traffic_id, limit).await
    }

    pub async fn apply_network_condition(
        &self,
        traffic_id: &str,
        condition: NetworkCondition,
    ) -> TrailResult<NetworkConditionState> {
        self.require_admission()?;
        self.network_traffic.change_condition(traffic_id, ConditionAction::Apply(condition)).await
    }

    pub async fn clear_network_condition(&self, traffic_id: &str) -> TrailResult<NetworkConditionState> {
        self.require_admission()?;
        self.network_traffic.change_condition(traffic_id, ConditionAction::Clear).await
    }

    pub async fn network_condition_state(&self, traffic_id: &str) -> TrailResult<NetworkConditionState> {
        self.require_admission()?;
        self.network_traffic.controller.condition_state(traffic_id).await
    }

    pub async fn reconcile_network_condition(&self, traffic_id: &str) -> TrailResult<NetworkConditionState> {
        self.require_admission()?;
        self.network_traffic.change_condition(traffic_id, ConditionAction::Reconcile).await
    }

    /// Signals each change of any traffic's network condition.
    pub fn network_condition_changes(&self) -> EventStream<()> {
        self.network_traffic.condition_signal.changes(None)
    }
}
