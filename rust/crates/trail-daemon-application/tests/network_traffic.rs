//! The daemon's network traffic: what a start sets up on the device and the host, how its state is
//! read, and what a stop, a failure and the daemon's shutdown take down.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use futures_util::{FutureExt, StreamExt};
use trail_base::testing::FakeRuntimeClock;
use trail_base::{Capabilities, CapabilityRequest, DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_application::{
    DaemonNetworkTrafficController, NetworkProxyFactory, NetworkProxyServing, NetworkTrafficConfiguration,
    materially_differs,
};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_network::{
    NetworkCondition, NetworkConditionProfile, NetworkConditionRuntimeState, NetworkEventBroker, NetworkEventDelivery,
    NetworkEventStreamCloseReason, NetworkProxyConfiguration, NetworkProxyConfigurationPayload,
    NetworkProxyProbePayload, NetworkProxyProbeRequest, NetworkProxyServerEndpoint, NetworkProxyServerProbe,
    NetworkTrafficInspector, NetworkTrafficLifecycle, NetworkTrafficStartRequest, NetworkTrafficState,
};
use trail_react_native::{CdpError, ReactNativeInspectorError};
use trail_runtime::{SessionClientKind, SessionOwnerRequest};
use trail_session::testing::{FakeIdGenerator, FakeSessionAdapter};
use trail_tools::{NetworkToolProvider, ToolCapabilityAvailability, ToolProvider, ToolSessionContext};

const APPLICATION: &str = "com.example.app";
const CERTIFICATE_PEM: &str = "-----BEGIN CERTIFICATE-----\nTRAIL-TEST\n-----END CERTIFICATE-----";

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

#[derive(Default)]
struct ProxyCalls {
    starts: usize,
    stops: usize,
    running: bool,
    condition: Option<NetworkConditionRuntimeState>,
}

#[derive(Default)]
struct FakeProxy(Mutex<ProxyCalls>);

impl FakeProxy {
    fn current(&self) -> TrailResult<NetworkConditionRuntimeState> {
        let calls = lock(&self.0);
        if !calls.running {
            return Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "Test proxy is stopped."));
        }
        Ok(calls
            .condition
            .unwrap_or(NetworkConditionRuntimeState { condition: NetworkCondition::UNLIMITED, generation: 0 }))
    }
}

#[async_trait]
impl NetworkProxyServing for FakeProxy {
    async fn start(&self) -> TrailResult<NetworkProxyServerEndpoint> {
        let mut calls = lock(&self.0);
        calls.starts += 1;
        calls.running = true;
        Ok(NetworkProxyServerEndpoint {
            host: "127.0.0.1".to_owned(),
            port: 18_888,
            certificate_authority_pem: CERTIFICATE_PEM.to_owned(),
        })
    }

    fn probe(&self) -> NetworkProxyServerProbe {
        let running = lock(&self.0).running;
        NetworkProxyServerProbe {
            running,
            host: running.then(|| "127.0.0.1".to_owned()),
            port: running.then_some(18_888),
            open_connection_count: if running { 3 } else { 0 },
        }
    }

    fn apply_network_condition(&self, condition: NetworkCondition) -> TrailResult<NetworkConditionRuntimeState> {
        let generation = self.current()?.generation + 1;
        let state = NetworkConditionRuntimeState { condition, generation };
        lock(&self.0).condition = Some(state);
        Ok(state)
    }

    fn clear_network_condition(&self) -> TrailResult<NetworkConditionRuntimeState> {
        self.apply_network_condition(NetworkCondition::UNLIMITED)
    }

    fn current_network_condition(&self) -> TrailResult<NetworkConditionRuntimeState> {
        self.current()
    }

    fn reconcile_network_condition(&self) -> TrailResult<NetworkConditionRuntimeState> {
        self.current()
    }

    async fn stop(&self) {
        let mut calls = lock(&self.0);
        if calls.running {
            calls.running = false;
            calls.stops += 1;
        }
    }
}

struct FakeNetworkProvider {
    namespace: DeviceNamespace,
    configure_failure: Option<TrailError>,
    configurations: Mutex<Vec<NetworkProxyConfiguration>>,
    clears: Mutex<usize>,
}

impl Capabilities for FakeNetworkProvider {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn NetworkToolProvider>(|| self.clone());
    }
}

#[async_trait]
impl ToolProvider for FakeNetworkProvider {
    fn provider_id(&self) -> &str {
        "traffic-network-provider"
    }

    fn namespace(&self) -> DeviceNamespace {
        self.namespace
    }

    async fn capabilities(&self, _context: &ToolSessionContext) -> TrailResult<Vec<ToolCapabilityAvailability>> {
        Ok(Vec::new())
    }
}

#[async_trait]
impl NetworkToolProvider for FakeNetworkProvider {
    async fn configure_network_proxy(
        &self,
        request: &NetworkProxyConfiguration,
        _context: &ToolSessionContext,
    ) -> TrailResult<NetworkProxyConfigurationPayload> {
        lock(&self.configurations).push(request.clone());
        if let Some(failure) = &self.configure_failure {
            return Err(failure.clone());
        }
        Ok(NetworkProxyConfigurationPayload {
            proxy: format!("{}:{}", request.host, request.port),
            mechanism: "test-hooks".to_owned(),
            ca_installed: request.ca_certificate_path.is_some(),
            requires_relaunch: true,
        })
    }

    async fn clear_network_proxy(&self, _context: &ToolSessionContext) -> TrailResult<()> {
        *lock(&self.clears) += 1;
        Ok(())
    }

    async fn probe_network_proxy(
        &self,
        request: &NetworkProxyProbeRequest,
        _context: &ToolSessionContext,
    ) -> TrailResult<NetworkProxyProbePayload> {
        Ok(NetworkProxyProbePayload {
            verified: true,
            traffic_id: Some(request.traffic_id.clone()),
            process_id: Some(42),
            reason: None,
        })
    }
}

struct Fixture {
    device_id: DeviceId,
    runtime: Arc<DaemonRuntimeService>,
    provider: Arc<FakeNetworkProvider>,
    broker: Arc<NetworkEventBroker>,
    proxy: Arc<FakeProxy>,
    controller: Arc<DaemonNetworkTrafficController>,
    _directory: tempfile::TempDir,
}

impl Fixture {
    fn new(suffix: &str) -> Self {
        Self::with(suffix, DeviceNamespace::IosSimulator, None)
    }

    fn with(suffix: &str, namespace: DeviceNamespace, configure_failure: Option<TrailError>) -> Self {
        let device_id = DeviceId::new(namespace, format!("traffic-{suffix}")).unwrap();
        let mut init =
            DeviceDescriptorInit::new(device_id.clone(), "Traffic Device", "Test", DeviceObservedState::Started, 1);
        init.boot_identity = Some(format!("traffic-boot-{suffix}"));
        let device = DeviceDescriptor::new(init).unwrap();
        let adapter =
            Arc::new(FakeSessionAdapter::with_fixtures("fake-traffic", namespace, vec![device], None, None, None));
        let provider = Arc::new(FakeNetworkProvider {
            namespace,
            configure_failure,
            configurations: Mutex::default(),
            clears: Mutex::default(),
        });
        let mut configuration =
            DaemonRuntimeServiceConfiguration::new(format!("daemon-traffic-{suffix}"), vec![adapter]);
        configuration.tool_providers = vec![provider.clone()];
        configuration.clock = Arc::new(FakeRuntimeClock::new(0));
        configuration.id_generator = Arc::new(FakeIdGenerator::new());
        let runtime = DaemonRuntimeService::new(configuration).unwrap();
        let broker = Arc::new(NetworkEventBroker::default());
        let proxy = Arc::new(FakeProxy::default());
        let directory = tempfile::tempdir().unwrap();
        let proxy_factory: NetworkProxyFactory = {
            let proxy = proxy.clone();
            Arc::new(move |_, _, _| {
                let proxy: Arc<dyn NetworkProxyServing> = proxy.clone();
                async move { Ok(proxy) }.boxed()
            })
        };
        let controller = DaemonNetworkTrafficController::new(NetworkTrafficConfiguration {
            runtime: runtime.clone(),
            broker: broker.clone(),
            data_directory: directory.path().to_path_buf(),
            proxy_factory,
            locate_react_native: Arc::new(|_, _| async { None }.boxed()),
            connect_react_native: Arc::new(|_, _| {
                async { Err(ReactNativeInspectorError::Cdp(CdpError::Closed("unused".to_owned()))) }.boxed()
            }),
            clock: Arc::new(FakeRuntimeClock::new(0)),
        });
        Self { device_id, runtime, provider, broker, proxy, controller, _directory: directory }
    }

    async fn start(&self, traffic_id: &str) -> TrailResult<NetworkTrafficState> {
        let request = NetworkTrafficStartRequest::new(APPLICATION, Some(traffic_id.to_owned())).unwrap();
        let owner = SessionOwnerRequest::new(
            SessionClientKind::Test,
            "traffic-controller-tests",
            "tools.network.traffic",
            traffic_id,
            None,
        )
        .unwrap();
        self.controller.start(&self.device_id, request, &owner).await
    }

    async fn stop(&self) -> NetworkTrafficState {
        self.controller.stop(&self.device_id).await.unwrap()
    }

    fn expect_no_lease(&self) {
        let session = self.runtime.session_snapshots().into_iter().next().expect("a Session");
        assert_eq!(session.refcount, 0);
        assert!(session.owners.is_empty());
    }
}

#[tokio::test]
async fn start_reports_reattach_status_verifies_the_traffic_and_stop_cleans_every_owner() {
    let fixture = Fixture::new("lifecycle");

    let started = fixture.start("traffic-lifecycle").await.unwrap();
    assert_eq!(started.lifecycle, NetworkTrafficLifecycle::ReattachRequired);
    assert_eq!(started.traffic_id.as_deref(), Some("traffic-lifecycle"));
    assert_eq!(started.application_id.as_deref(), Some(APPLICATION));
    assert!(started.session_id.is_some());
    assert!(started.generation.is_some());
    assert_eq!(started.proxy.as_deref(), Some("127.0.0.1:18888"));
    assert_eq!(started.mechanism.as_deref(), Some("test-hooks"));
    assert_eq!(started.ca_installed, Some(true));
    assert_eq!(started.requires_relaunch, Some(true));
    assert_eq!(started.verified, Some(false));

    let configuration = lock(&fixture.provider.configurations).last().cloned().expect("a configuration");
    assert_eq!(configuration.traffic_id, "traffic-lifecycle");
    assert_eq!(configuration.application_id, APPLICATION);
    let certificate = configuration.ca_certificate_path.expect("a certificate path");
    assert_eq!(std::fs::read_to_string(certificate).unwrap(), CERTIFICATE_PEM);

    let subscription = fixture.broker.subscribe(&fixture.device_id, "traffic-lifecycle").unwrap();
    let refreshed = fixture.controller.state(&fixture.device_id).await.unwrap();
    assert_eq!(refreshed.lifecycle, NetworkTrafficLifecycle::Intercepting);
    assert_eq!(refreshed.verified, Some(true));
    // Verified after the relaunch: the relaunch is done and no reader keeps asking for it.
    assert_eq!(refreshed.requires_relaunch, Some(false));
    assert_eq!(refreshed.open_connection_count, 3);

    let stopped = fixture.stop().await;
    assert_eq!(stopped.lifecycle, NetworkTrafficLifecycle::Off);
    assert_eq!(stopped.reason, None);
    assert_eq!(*lock(&fixture.provider.clears), 1);
    assert_eq!(lock(&fixture.proxy.0).stops, 1);
    assert_eq!(
        subscription.subscriber.next().await,
        Some(NetworkEventDelivery::Closed(NetworkEventStreamCloseReason::TrafficStopped))
    );
    fixture.expect_no_lease();
}

#[tokio::test]
async fn android_traffic_translates_the_host_listener_to_the_emulator_gateway() {
    let fixture = Fixture::with("android-host", DeviceNamespace::AndroidEmulator, None);

    let started = fixture.start("traffic-android-host").await.unwrap();

    assert_eq!(started.proxy.as_deref(), Some("10.0.2.2:18888"));
    let configuration = lock(&fixture.provider.configurations).last().cloned().expect("a configuration");
    assert_eq!(configuration.host, "10.0.2.2");
    assert_eq!(configuration.port, 18_888);
    fixture.stop().await;
}

#[tokio::test]
async fn a_failed_start_rolls_back_the_guest_the_proxy_the_broker_and_the_session() {
    let failure = TrailError::new(TrailErrorCode::HostTransportUnavailable, "test configure failure");
    let fixture = Fixture::with("rollback", DeviceNamespace::IosSimulator, Some(failure.clone()));

    let error = fixture.start("traffic-rollback").await.unwrap_err();

    assert_eq!(error.code, failure.code);
    assert_eq!(lock(&fixture.proxy.0).starts, 1);
    assert_eq!(lock(&fixture.proxy.0).stops, 1);
    assert_eq!(*lock(&fixture.provider.clears), 0);
    assert!(fixture.broker.subscribe(&fixture.device_id, "traffic-rollback").is_err());
    fixture.expect_no_lease();
    let state = fixture.controller.state(&fixture.device_id).await.unwrap();
    assert_eq!(state.lifecycle, NetworkTrafficLifecycle::Off);
}

#[tokio::test]
async fn shutdown_closes_the_active_traffic_and_admits_none_any_more() {
    let fixture = Fixture::new("shutdown");
    fixture.start("traffic-shutdown").await.unwrap();
    let subscription = fixture.broker.subscribe(&fixture.device_id, "traffic-shutdown").unwrap();

    fixture.controller.shutdown().await;
    fixture.controller.shutdown().await;

    assert_eq!(*lock(&fixture.provider.clears), 1);
    assert_eq!(lock(&fixture.proxy.0).stops, 1);
    assert_eq!(
        subscription.subscriber.next().await,
        Some(NetworkEventDelivery::Closed(NetworkEventStreamCloseReason::DaemonShutdown))
    );
    fixture.expect_no_lease();
    let refused = fixture.start("traffic-after-shutdown").await.unwrap_err();
    assert_eq!(refused.code, TrailErrorCode::DaemonUnavailable);
}

#[tokio::test]
async fn a_condition_is_applied_read_back_reconciled_and_cleared_on_the_active_traffic() {
    let fixture = Fixture::new("conditioner");
    fixture.start("traffic-conditioner").await.unwrap();
    let edge = NetworkCondition::preset(NetworkConditionProfile::Edge).unwrap();

    let applied = fixture.controller.apply_condition("traffic-conditioner", edge).unwrap();
    assert_eq!(applied.traffic_id, "traffic-conditioner");
    assert_eq!(applied.condition, edge);
    assert_eq!(applied.generation, 1);
    assert_eq!(fixture.controller.condition_state("traffic-conditioner").unwrap(), applied);
    assert_eq!(fixture.controller.reconcile_condition("traffic-conditioner").unwrap(), applied);

    let cleared = fixture.controller.clear_condition("traffic-conditioner").unwrap();
    assert_eq!(cleared.condition, NetworkCondition::UNLIMITED);
    assert_eq!(cleared.generation, 2);

    fixture.stop().await;
    assert!(fixture.controller.condition_state("traffic-conditioner").is_err());
}

#[tokio::test]
async fn starting_and_stopping_the_traffic_each_signal_the_devices_observers() {
    let fixture = Fixture::new("changes");
    let mut changes = fixture.controller.changes(&fixture.device_id);
    let other = DeviceId::new(DeviceNamespace::IosSimulator, "traffic-other").unwrap();
    let mut elsewhere = fixture.controller.changes(&other);

    fixture.start("traffic-changes").await.unwrap();
    assert!(changes.next().await.is_some());
    fixture.stop().await;
    assert!(changes.next().await.is_some());

    assert!(elsewhere.next().now_or_never().is_none());
}

#[test]
fn the_open_connection_count_alone_is_not_a_change() {
    let device = DeviceId::new(DeviceNamespace::IosSimulator, "material").unwrap();
    let mut base = NetworkTrafficState::new(device, NetworkTrafficLifecycle::Intercepting);
    base.traffic_id = Some("t".to_owned());
    base.application_id = Some(APPLICATION.to_owned());

    let mut busier = base.clone();
    busier.open_connection_count = 7;
    let mut reattach = base.clone();
    reattach.lifecycle = NetworkTrafficLifecycle::ReattachRequired;
    let mut inspected = base.clone();
    inspected.inspector = Some(NetworkTrafficInspector::new("127.0.0.1:8081", "1-2", None));

    assert!(!materially_differs(Some(&base), Some(&busier)));
    assert!(materially_differs(Some(&base), Some(&reattach)));
    assert!(materially_differs(Some(&base), Some(&inspected)));
    assert!(materially_differs(None, Some(&base)));
    assert!(materially_differs(Some(&base), None));
    assert!(!materially_differs(None, None));
}
