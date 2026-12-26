//! The body of one captured flow, found through the events the traffic retained.

use trail_client_models::{NetworkBodyDirection, NetworkBodyReadResult};

use crate::{TrailClient, TrailClientError, TrailClientErrorCode, TrailClientResult};

impl TrailClient {
    pub async fn read_network_flow_body(
        &self,
        traffic_id: &str,
        flow_id: &str,
        direction: NetworkBodyDirection,
    ) -> TrailClientResult<NetworkBodyReadResult> {
        let backfill = self.read_network_event_backfill(traffic_id, 5_000).await?;
        let Some(reference) = backfill.body_reference(flow_id, direction) else {
            return Err(TrailClientError::new(
                TrailClientErrorCode::TargetNotFound,
                format!("The traffic retained no {} body for this flow.", direction.as_str()),
            )
            .detail("trafficId", traffic_id)
            .detail("flowId", flow_id)
            .detail("direction", direction.as_str()));
        };
        self.read_network_body(traffic_id, reference).await
    }
}
