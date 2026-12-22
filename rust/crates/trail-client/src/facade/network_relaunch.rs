//! Starting a Network traffic and, when the application has to attach again, relaunching it.

use futures_util::StreamExt as _;
use trail_base::ContinuousRuntimeClock;
use trail_client_models::{ApplicationLaunchOptions, NetworkTrafficLifecycle, NetworkTrafficState};

use super::mapped;
use crate::network_traffic_relaunch::NetworkTrafficRelaunch;
use crate::{TrailClient, TrailClientResult, TrailObservationTopic, TrailObserved, TrailObservedReading};

impl TrailClient {
    /// Relaunches the application so the device's traffic attaches to it, then returns the traffic
    /// once it intercepts. See [`NetworkTrafficRelaunch`].
    pub async fn relaunch_for_network_traffic(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<NetworkTrafficState> {
        let relaunch = async {
            let options = ApplicationLaunchOptions { relaunch: true, arguments: Vec::new() };
            self.launch_application(device_id, Some(application_id), &options).await.map(|_| ())
        };
        // The available readings of the observation; unavailable readings, reconnects and the like
        // are skipped, and the deadline of the run bounds the wait.
        let readings = self.observe(TrailObservationTopic::network_traffic(device_id)).filter_map(|element| async {
            match element {
                Ok(TrailObserved::Value { value: TrailObservedReading::Available(state), .. }) => Some(Ok(state)),
                Ok(_) => None,
                Err(error) => Some(Err(error)),
            }
        });
        let attached = NetworkTrafficRelaunch::run(
            application_id,
            relaunch,
            readings,
            self.network_traffic_state_response(device_id),
            NetworkTrafficRelaunch::DEFAULT_TIMEOUT,
            &ContinuousRuntimeClock::shared(),
        )
        .await?;
        mapped(attached)
    }

    /// Starts the traffic and, with `relaunch`, relaunches the application when the traffic needs
    /// it to attach (`reattach-required`), returning the intercepting traffic.
    pub async fn start_network_traffic_relaunching(
        &self,
        device_id: &str,
        application_id: &str,
        traffic_id: Option<&str>,
        relaunch: bool,
    ) -> TrailClientResult<NetworkTrafficState> {
        let started = self.start_network_traffic(device_id, application_id, traffic_id).await?;
        if !relaunch || started.lifecycle != NetworkTrafficLifecycle::ReattachRequired {
            return Ok(started);
        }
        self.relaunch_for_network_traffic(device_id, application_id).await
    }
}
