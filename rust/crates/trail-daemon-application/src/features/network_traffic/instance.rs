use super::{
    ActiveTraffic, ConditionAction, DaemonNetworkTrafficController, DeviceId, LOG, LogValue, NetworkConditionState,
    NetworkTrafficArtifactStore, NetworkTrafficLifecycle, NetworkTrafficSource, NetworkTrafficState, OpenedSession,
    TrafficSource, TrailError, TrailErrorCode, opened_state,
};
use std::sync::Arc;
use trail_base::{OwnedTask, TrailResult};
use trail_network::NetworkProxyEventPump;
use trail_tools::AppTrafficSink;

struct AppCondition {
    control: Box<dyn trail_tools::AppConnectivity>,
    generation: u64,
    applied: bool,
    needs_clear: bool,
}

impl AppCondition {
    fn new(control: Box<dyn trail_tools::AppConnectivity>) -> Self {
        Self { control, generation: 0, applied: false, needs_clear: false }
    }

    async fn run(&mut self, traffic_id: &str, action: ConditionAction) -> TrailResult<NetworkConditionState> {
        use trail_network::NetworkConditionProfile;
        let set =
            match action {
                ConditionAction::Read => None,
                ConditionAction::Clear => Some(false),
                ConditionAction::Reconcile => Some(self.applied),
                ConditionAction::Apply(condition) => match condition.profile {
                    NetworkConditionProfile::Offline => Some(true),
                    NetworkConditionProfile::Unlimited => Some(false),
                    _ => return Err(TrailError::new(
                        TrailErrorCode::CapabilityUnavailable,
                        "App connectivity supports offline and unlimited only. The allowed local port is unaffected.",
                    )
                    .detail("trafficId", traffic_id)
                    .detail("reason", "app_connectivity_only")),
                },
            };
        let generation = if matches!(action, ConditionAction::Apply(_) | ConditionAction::Clear) {
            self.generation.checked_add(1).ok_or_else(|| {
                TrailError::new(TrailErrorCode::Internal, "Network condition generation is exhausted.")
            })?
        } else {
            self.generation
        };
        // The command may reach the engine even if readback fails. Stop must
        // clear a possible override before a new traffic takes over.
        if set == Some(true) {
            self.needs_clear = true;
        }
        let offline = self.control.offline(set).await?;
        self.needs_clear = offline;
        if set.is_some_and(|requested| requested != offline) {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The app did not confirm the requested connectivity state.",
            )
            .detail("trafficId", traffic_id));
        }
        if let Some(value) = set {
            self.generation = generation;
            self.applied = value;
        }
        NetworkConditionState::app_connectivity(traffic_id, offline, generation)
    }

    async fn restore(&mut self) -> TrailResult<()> {
        if self.needs_clear && self.control.offline(Some(false)).await? {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The app is still reporting an offline override.",
            ));
        }
        Ok(())
    }
}

/// One HTTP reader feeding the same artifact journal, body store and event stream as a proxy.
pub(super) struct AppTraffic {
    pump: NetworkProxyEventPump,
    reader: OwnedTask<()>,
    connectivity: tokio::sync::Mutex<Option<AppCondition>>,
}

impl AppTraffic {
    pub(super) async fn condition(
        &self,
        traffic_id: &str,
        action: ConditionAction,
    ) -> TrailResult<NetworkConditionState> {
        let mut slot = self.connectivity.lock().await;
        let condition = slot.as_mut().ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "App connectivity control is unavailable for this traffic.",
            )
            .detail("trafficId", traffic_id)
            .detail("source", NetworkTrafficSource::Instance.as_str())
        })?;
        condition.run(traffic_id, action).await
    }

    pub(super) async fn stop(&self) -> TrailResult<()> {
        self.reader.cancel();
        let condition = self.connectivity.lock().await.take();
        let result = match condition {
            Some(mut condition) => condition.restore().await,
            None => Ok(()),
        };
        self.pump.finish().await;
        result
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
        let connectivity = tokio::sync::Mutex::new(read.connectivity.map(AppCondition::new));
        let (start, ready) = tokio::sync::oneshot::channel();
        let controller = Arc::downgrade(self);
        let device = device_id.clone();
        let reader = OwnedTask::spawn(async move {
            let Ok(source) = ready.await else { return };
            if let Err(error) = read.events.await {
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
        let source = Arc::new(AppTraffic { pump, reader, connectivity });
        let mut state =
            opened_state(device_id, NetworkTrafficLifecycle::Intercepting, traffic_id, application_id, &opened);
        state.source = Some(NetworkTrafficSource::Instance);
        state.mechanism = Some("app-instance-http".to_owned());
        state.verified = Some(true);
        state.requires_relaunch = Some(false);
        let active = ActiveTraffic { state: state.clone(), opened, source: TrafficSource::Instance(source.clone()) };
        if let Err(error) = self.publish(device_id, active) {
            source.stop().await?;
            return Err(error);
        }
        if start.send(Arc::downgrade(&source)).is_err() {
            LOG.debug("App traffic ended before its first event", &[]);
        }
        Ok(state)
    }
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, Ordering};
    use trail_network::{NetworkCondition, NetworkConditionProfile};

    struct Simulated {
        state: Arc<AtomicBool>,
        loses_reply: bool,
    }

    #[async_trait::async_trait]
    impl trail_tools::AppConnectivity for Simulated {
        async fn offline(&mut self, set: Option<bool>) -> TrailResult<bool> {
            if let Some(value) = set {
                self.state.store(value, Ordering::SeqCst);
                if std::mem::take(&mut self.loses_reply) {
                    return Err(TrailError::new(TrailErrorCode::RunnerUnavailable, "No readback."));
                }
            }
            Ok(self.state.load(Ordering::SeqCst))
        }
    }

    #[tokio::test]
    async fn app_connectivity_does_not_claim_proxy_profiles_and_reconciles_only_confirmed_changes() {
        let state = Arc::new(AtomicBool::new(false));
        let mut app = AppCondition::new(Box::new(Simulated { state: state.clone(), loses_reply: false }));
        for profile in [NetworkConditionProfile::Wifi, NetworkConditionProfile::ThreeG, NetworkConditionProfile::Edge] {
            let condition = NetworkCondition::preset(profile).unwrap();
            let error = app.run("local", ConditionAction::Apply(condition)).await.unwrap_err();
            assert_eq!(error.detail_value("reason"), Some("app_connectivity_only"));
        }
        let custom = NetworkCondition::custom(1000, 1000, 0).unwrap();
        assert!(app.run("local", ConditionAction::Apply(custom)).await.is_err());
        let first = app.run("local", ConditionAction::Read).await.unwrap();
        assert_eq!(first.generation, 0);
        assert_eq!(first.condition, NetworkCondition::UNLIMITED);
        let offline = NetworkCondition::preset(NetworkConditionProfile::Offline).unwrap();
        let active = app.run("local", ConditionAction::Apply(offline)).await.unwrap();
        assert_eq!(active.app_connectivity_only, Some(true));
        assert_eq!(active.generation, 1);
        assert_eq!(app.run("local", ConditionAction::Read).await.unwrap(), active);
        state.store(false, Ordering::SeqCst);
        assert!(!app.run("local", ConditionAction::Read).await.unwrap().condition.offline);
        assert_eq!(app.run("local", ConditionAction::Reconcile).await.unwrap(), active);
        let clear = app.run("local", ConditionAction::Clear).await.unwrap();
        assert_eq!(clear.generation, 2);
        assert!(!state.load(Ordering::SeqCst));
        app.run("local", ConditionAction::Apply(offline)).await.unwrap();
        app.restore().await.unwrap();
        assert!(!state.load(Ordering::SeqCst));
    }

    #[tokio::test]
    async fn app_connectivity_is_restored_even_if_only_the_request_arrived() {
        let state = Arc::new(AtomicBool::new(false));
        let mut app = AppCondition::new(Box::new(Simulated { state: state.clone(), loses_reply: true }));
        let offline = NetworkCondition::preset(NetworkConditionProfile::Offline).unwrap();
        assert!(app.run("local", ConditionAction::Apply(offline)).await.is_err());
        assert_eq!(app.generation, 0);
        assert!(state.load(Ordering::SeqCst));
        app.restore().await.unwrap();
        assert!(!state.load(Ordering::SeqCst));
    }
}
