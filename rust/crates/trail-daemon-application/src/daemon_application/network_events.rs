//! Network event streams: a connection follows the live events of one traffic on its device.

use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::{NetworkEventStreamController, SessionHoldReleaseReason};
use trail_network::{NetworkEventBroker, NetworkEventStreamCloseReason};
use trail_runtime::SessionOwnerRequest;

use super::DaemonApplication;
use super::connections::{stopped_admission, vacate};
use crate::DeviceOccupant;

#[async_trait]
impl DeviceOccupant for NetworkEventStreamController {
    fn device_id(&self) -> &DeviceId {
        &self.opened.session.device_id
    }

    async fn end(&self, reason: SessionHoldReleaseReason) {
        self.close(close_reason(reason)).await;
    }
}

fn close_reason(reason: SessionHoldReleaseReason) -> NetworkEventStreamCloseReason {
    match reason {
        SessionHoldReleaseReason::ClientRequest => NetworkEventStreamCloseReason::ClientRequest,
        SessionHoldReleaseReason::Disconnected => NetworkEventStreamCloseReason::Disconnected,
        SessionHoldReleaseReason::Cancelled => NetworkEventStreamCloseReason::Cancelled,
        SessionHoldReleaseReason::DaemonShutdown => NetworkEventStreamCloseReason::DaemonShutdown,
        SessionHoldReleaseReason::Invalidated => NetworkEventStreamCloseReason::Invalidated,
    }
}

impl DaemonApplication {
    /// Where each traffic's events go: the traffic publishes them, streams and flow queries read
    /// them.
    pub fn network_event_broker(&self) -> &Arc<NetworkEventBroker> {
        &self.network_events.broker
    }

    /// Opens the connection's stream of `traffic_id`, which must be active on `device_id`. The
    /// opening runs to its end; one whose connection went away meanwhile, or that the daemon's
    /// shutdown overtook, is closed before it is answered.
    pub async fn open_network_event_stream(
        &self,
        connection_id: &str,
        device_id: &DeviceId,
        traffic_id: &str,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<Arc<NetworkEventStreamController>> {
        let _work = self.admit_work()?;
        if connection_id.is_empty() || traffic_id.is_empty() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Network event stream identity must not be empty.",
            ));
        }
        // A device transition ends the stream even when the Session lives through it.
        let place = self.occupants.reserve_opening(
            connection_id,
            device_id,
            false,
            "A daemon connection is already bound to this identifier.",
        )?;
        let broker = self.network_events.broker.clone();
        let opened = self.runtime.open_session(device_id, owner).await?;
        let subscription = match broker.subscribe(device_id, traffic_id) {
            Ok(subscription) => subscription,
            Err(error) => {
                opened.handle.close();
                return Err(error);
            }
        };
        let stream_id = format!("network-stream-{}", uuid::Uuid::new_v4());
        let controller = Arc::new(NetworkEventStreamController::new(
            connection_id,
            stream_id,
            opened,
            broker,
            subscription,
            vacate(&self.occupants),
        ));
        if let Err(_place) = place.bind(controller.clone()) {
            controller.close(NetworkEventStreamCloseReason::DaemonShutdown).await;
            return Err(stopped_admission("The daemon stopped admission while opening Network events."));
        }
        Ok(controller)
    }

    /// Ends the opening of a connection that went away. False when it opens nothing.
    pub fn terminate_pending_network_event_open(&self, connection_id: &str) -> bool {
        self.occupants.terminate_pending(connection_id)
    }
}
