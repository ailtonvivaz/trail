use super::{
    ActiveTraffic, DaemonNetworkTrafficController, DeviceId, LOG, LogValue, NetworkTrafficArtifactStore,
    NetworkTrafficLifecycle, NetworkTrafficSource, NetworkTrafficState, OpenedSession, TrafficSource, opened_state,
};
use std::sync::Arc;
use trail_base::{OwnedTask, TrailResult};
use trail_network::NetworkProxyEventPump;
use trail_tools::AppTrafficSink;

/// One HTTP reader feeding the same artifact journal, body store and event stream as a proxy.
pub(super) struct AppTraffic {
    pump: NetworkProxyEventPump,
    reader: OwnedTask<()>,
}

impl AppTraffic {
    pub(super) async fn stop(&self) {
        self.reader.cancel();
        self.pump.finish().await;
    }
}

impl DaemonNetworkTrafficController {
    pub(super) async fn attach_instance(
        self: &Arc<Self>,
        device_id: &DeviceId,
        traffic_id: &str,
        application_id: &str,
        opened: Arc<OpenedSession>,
        store: Arc<NetworkTrafficArtifactStore>,
    ) -> TrailResult<NetworkTrafficState> {
        let (event_sink, dropped) = self.sinks(device_id, traffic_id);
        let pump = NetworkProxyEventPump::new(
            NetworkProxyEventPump::DEFAULT_MAXIMUM_EVENTS,
            NetworkProxyEventPump::DEFAULT_MAXIMUM_BYTES,
            Some(store),
            event_sink,
            dropped.clone(),
        );
        let sink = AppTrafficSink { observation: pump.offer_function(), dropped };
        let read =
            match self.configuration.runtime.read_app_traffic_using(opened.handle.access(), application_id, sink).await
            {
                Ok(reader) => reader,
                Err(error) => {
                    pump.finish().await;
                    return Err(error);
                }
            };
        let (start, ready) = tokio::sync::oneshot::channel();
        let controller = Arc::downgrade(self);
        let device = device_id.clone();
        let reader = OwnedTask::spawn(async move {
            let Ok(source) = ready.await else { return };
            if let Err(error) = read.await {
                LOG.debug("App traffic ended", &[("error.code", LogValue::public(error.code))]);
            }
            if let Some(controller) = controller.upgrade() {
                // Cleanup cancels this task. A late exit must never stop a replacement
                // reader, even when a client explicitly reused the same traffic ID.
                tokio::spawn(async move {
                    controller.stop_matching(&device, Some(source)).await;
                });
            }
        });
        let source = Arc::new(AppTraffic { pump, reader });
        let mut state =
            opened_state(device_id, NetworkTrafficLifecycle::Intercepting, traffic_id, application_id, &opened);
        state.source = Some(NetworkTrafficSource::Instance);
        state.mechanism = Some("app-instance-http".to_owned());
        state.verified = Some(true);
        state.requires_relaunch = Some(false);
        let active = ActiveTraffic { state: state.clone(), opened, source: TrafficSource::Instance(source.clone()) };
        if let Err(error) = self.publish(device_id, active) {
            source.stop().await;
            return Err(error);
        }
        if start.send(Arc::downgrade(&source)).is_err() {
            LOG.debug("App traffic ended before its first event", &[]);
        }
        Ok(state)
    }
}
