//! The daemon's network traffic: what a start sets up on the device and the host, how its state is
//! read, and what a stop, a failure and the daemon's shutdown take down.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use futures_util::FutureExt;
use serde_json::{Value, json};
use tokio::sync::mpsc;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{Capabilities, CapabilityRequest, DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_application::{
    DaemonNetworkTrafficController, NetworkProxyFactory, NetworkProxyServing, NetworkTrafficConfiguration,
    ReactNativeLocating, materially_differs,
};
use trail_daemon_runtime::{ConnectReactNative, DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_network::{
    NetworkCondition, NetworkConditionProfile, NetworkConditionRuntimeState, NetworkEventBroker, NetworkEventDelivery,
    NetworkEventKind, NetworkEventStreamCloseReason, NetworkProxyConfiguration, NetworkProxyConfigurationPayload,
    NetworkProxyProbePayload, NetworkProxyProbeRequest, NetworkProxyServerEndpoint, NetworkProxyServerProbe,
    NetworkTrafficInspector, NetworkTrafficLifecycle, NetworkTrafficSource, NetworkTrafficStartRequest,
    NetworkTrafficState,
};
use trail_react_native::{
    CdpConnection, CdpError, CdpSession, CdpTransport, CdpTransportError, MetroEndpoint, MetroTarget,
    ReactNativeInspectionState, ReactNativeInspectorError, ReactNativeLocated, ReactNativeStatus,
    ReactNativeStatusTarget, ReactNativeTargetCapabilities,
};
use trail_runtime::{SessionClientKind, SessionOwnerRequest};
use trail_session::testing::{FakeIdGenerator, FakeSessionAdapter, FakeSessionStage, FakeStageFault};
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

#[derive(Default)]
struct FakeInspection {
    stops: Mutex<usize>,
    read: trail_session::testing::FakeStageBarrier,
    end: trail_session::testing::FakeStageBarrier,
    fail_stop: Mutex<bool>,
    recovered: tokio::sync::Notify,
}

#[async_trait]
impl trail_network::DebugTraffic for FakeInspection {
    async fn next(&self) -> TrailResult<Vec<trail_network::NetworkProxyObservation>> {
        self.read.arrive_and_wait().await;
        if self.read.arrivals() > 1 {
            self.end.arrive_and_wait().await;
            return Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "private"));
        }
        trail_network::http_archive_entry(
            br#"{"startedDateTime":"2026-01-01T12:00:00Z",
            "request":{"method":"GET","url":"https://example.com/path?private"},
            "response":{"status":200,"content":{"text":"sample"}}}"#,
            "flow",
        )
    }

    async fn stop(&self) -> TrailResult<()> {
        *lock(&self.stops) += 1;
        if *lock(&self.fail_stop) {
            return Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "private"));
        }
        Ok(())
    }

    async fn turned_off(&self) {
        self.recovered.notified().await;
    }
}

#[async_trait]
impl trail_tools::DebugNetworkToolProvider for FakeNetworkProvider {
    async fn inspect_http(
        &self,
        app: &str,
        _: &ToolSessionContext,
    ) -> TrailResult<Arc<dyn trail_network::DebugTraffic>> {
        let reader = Arc::new(FakeInspection::default());
        reader.read.close();
        reader.end.close();
        lock(&self.inspections).push((app.to_owned(), reader.clone()));
        self.opening.arrive_and_wait().await;
        Ok(reader)
    }
}

struct FakeNetworkProvider {
    opening: trail_session::testing::FakeStageBarrier,
    inspections: Mutex<Vec<(String, Arc<FakeInspection>)>>,
    namespace: DeviceNamespace,
    configure_failure: Option<TrailError>,
    /// The device whose Runner the next `prepare_network_proxy` takes down.
    restarts: Mutex<Option<Arc<FakeSessionAdapter>>>,
    generations: Mutex<Vec<u64>>,
    configurations: Mutex<Vec<NetworkProxyConfiguration>>,
    clears: Mutex<usize>,
    debugger: Mutex<Option<tokio::sync::mpsc::Sender<trail_network::NetworkProxyObservation>>>,
}

impl Capabilities for FakeNetworkProvider {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn trail_tools::DebugNetworkToolProvider>(|| self.clone());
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
    async fn debug_traffic(
        &self,
        app: &str,
        offer: trail_network::NetworkProxyEventOffer,
        _context: &ToolSessionContext,
    ) -> TrailResult<trail_tools::DebugTrafficReader> {
        assert_eq!(app, APPLICATION);
        if let Some(error) = &self.configure_failure {
            return Err(error.clone());
        }
        let (tx, mut rx) = tokio::sync::mpsc::channel(1);
        *lock(&self.debugger) = Some(tx);
        Ok(Box::pin(async move {
            while let Some(event) = rx.recv().await {
                offer(event);
            }
        }))
    }

    async fn prepare_network_proxy(&self, _context: &ToolSessionContext) -> TrailResult<bool> {
        let Some(adapter) = lock(&self.restarts).take() else { return Ok(false) };
        let gone = TrailError::new(TrailErrorCode::RunnerUnavailable, "The Runner is gone.").retryable(true);
        adapter.set_fault(Some(FakeStageFault::once(gone)), FakeSessionStage::Ping);
        Ok(true)
    }

    async fn configure_network_proxy(
        &self,
        request: &NetworkProxyConfiguration,
        context: &ToolSessionContext,
    ) -> TrailResult<NetworkProxyConfigurationPayload> {
        lock(&self.generations).push(context.generation());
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
    adapter: Arc<FakeSessionAdapter>,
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
        let connect: ConnectReactNative = Arc::new(|_, _| {
            async { Err(ReactNativeInspectorError::Cdp(CdpError::Closed("unused".to_owned()))) }.boxed()
        });
        Self::build(suffix, namespace, configure_failure, Arc::new(|_, _| async { None }.boxed()), connect)
    }

    fn react_native(
        suffix: &str,
        configure_failure: Option<TrailError>,
        locate: ReactNativeLocating,
        connect: ConnectReactNative,
    ) -> Self {
        Self::build(suffix, DeviceNamespace::IosSimulator, configure_failure, locate, connect)
    }

    fn build(
        suffix: &str,
        namespace: DeviceNamespace,
        configure_failure: Option<TrailError>,
        locate_react_native: ReactNativeLocating,
        connect_react_native: ConnectReactNative,
    ) -> Self {
        let device_id = DeviceId::new(namespace, format!("traffic-{suffix}")).unwrap();
        let mut init =
            DeviceDescriptorInit::new(device_id.clone(), "Traffic Device", "Test", DeviceObservedState::Started, 1);
        init.boot_identity = Some(format!("traffic-boot-{suffix}"));
        if matches!(namespace, DeviceNamespace::AndroidDevice | DeviceNamespace::IosDevice) {
            use trail_device::{DeviceTransport, PhysicalDeviceConnection};
            let transport =
                if namespace == DeviceNamespace::IosDevice { DeviceTransport::Usb } else { DeviceTransport::Network };
            init.physical_connection =
                Some(PhysicalDeviceConnection::new([transport], transport, "Example Phone", None, None).unwrap());
        }
        let device = DeviceDescriptor::new(init).unwrap();
        let adapter =
            Arc::new(FakeSessionAdapter::with_fixtures("fake-traffic", namespace, vec![device], None, None, None));
        let provider = Arc::new(FakeNetworkProvider {
            inspections: Mutex::default(),
            opening: Default::default(),
            namespace,
            configure_failure,
            restarts: Mutex::default(),
            generations: Mutex::default(),
            configurations: Mutex::default(),
            debugger: Mutex::new(None),
            clears: Mutex::default(),
        });
        let mut configuration =
            DaemonRuntimeServiceConfiguration::new(format!("daemon-traffic-{suffix}"), vec![adapter.clone()]);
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
            locate_react_native,
            connect_react_native,
            clock: Arc::new(FakeRuntimeClock::new(0)),
        });
        Self { device_id, runtime, adapter, provider, broker, proxy, controller, _directory: directory }
    }

    async fn start(&self, traffic_id: &str) -> TrailResult<NetworkTrafficState> {
        self.start_with_mode(traffic_id, false).await
    }

    async fn start_with_mode(&self, traffic_id: &str, javascript_only: bool) -> TrailResult<NetworkTrafficState> {
        let mut request = NetworkTrafficStartRequest::new(APPLICATION, Some(traffic_id.to_owned())).unwrap();
        request.javascript_only = javascript_only;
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

/// The first traffic of a boot restarts adbd, which takes the Runner down: the device is configured
/// on the Session that follows, the one the traffic keeps.
#[tokio::test]
async fn a_traffic_whose_preparation_drops_the_runner_rides_the_next_session() {
    let fixture = Fixture::new("restart");
    *lock(&fixture.provider.restarts) = Some(fixture.adapter.clone());

    let started = fixture.start("traffic-restart").await.unwrap();

    assert_eq!(*lock(&fixture.provider.generations), vec![2]);
    assert_eq!(started.generation, Some(2));
    fixture.stop().await;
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

    let applied = fixture.controller.apply_condition("traffic-conditioner", edge).await.unwrap();
    assert_eq!(applied.traffic_id, "traffic-conditioner");
    assert_eq!(applied.condition, edge);
    assert_eq!(applied.generation, 1);
    assert_eq!(fixture.controller.condition_state("traffic-conditioner").await.unwrap(), applied);
    assert_eq!(fixture.controller.reconcile_condition("traffic-conditioner").await.unwrap(), applied);

    let cleared = fixture.controller.clear_condition("traffic-conditioner").await.unwrap();
    assert_eq!(cleared.condition, NetworkCondition::UNLIMITED);
    assert_eq!(cleared.generation, 2);

    fixture.stop().await;
    assert!(fixture.controller.condition_state("traffic-conditioner").await.is_err());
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

/// A target behind Metro: answers every call, scripts one fetch after `Network.enable`, and can
/// refuse the Network domain like a Hermes without network inspection.
struct FakeReactNativeTarget {
    refuses_network: bool,
    sender: mpsc::UnboundedSender<Result<String, CdpTransportError>>,
    inbox: tokio::sync::Mutex<mpsc::UnboundedReceiver<Result<String, CdpTransportError>>>,
}

impl FakeReactNativeTarget {
    fn new(refuses_network: bool) -> Arc<Self> {
        let (sender, inbox) = mpsc::unbounded_channel();
        Arc::new(Self { refuses_network, sender, inbox: tokio::sync::Mutex::new(inbox) })
    }

    fn push(&self, frame: String) {
        // The socket may be gone already.
        let _ = self.sender.send(Ok(frame));
    }
}

#[async_trait]
impl CdpTransport for FakeReactNativeTarget {
    async fn send(&self, text: String) -> Result<(), CdpTransportError> {
        let object: Value = serde_json::from_str(&text).unwrap();
        let id = &object["id"];
        match object["method"].as_str().unwrap() {
            "Network.enable" if self.refuses_network => self.push(format!(
                r#"{{"id":{id},"error":{{"code":-32601,"message":"Unsupported method 'Network.enable'"}}}}"#
            )),
            "Network.enable" => {
                self.push(format!(r#"{{"id":{id},"result":{{}}}}"#));
                for frame in [
                    r#"{"method":"ReactNativeApplication.metadataUpdated","params":{"reactNativeVersion":"0.86.0"}}"#,
                    r#"{"method":"Network.requestWillBeSent","params":{"requestId":"2","timestamp":10.0,"wallTime":1793453674.4,"request":{"url":"https://httpbin.org/json","method":"GET","headers":{}}}}"#,
                    r#"{"method":"Network.responseReceived","params":{"requestId":"2","response":{"status":200,"headers":{"Content-Type":"application/json"},"mimeType":"application/json"}}}"#,
                    r#"{"method":"Network.loadingFinished","params":{"requestId":"2","timestamp":10.5}}"#,
                ] {
                    self.push(frame.to_owned());
                }
            }
            "Network.getResponseBody" => self
                .push(json!({ "id": id, "result": { "body": "{\"ok\":true}", "base64Encoded": false } }).to_string()),
            _ => self.push(format!(r#"{{"id":{id},"result":{{}}}}"#)),
        }
        Ok(())
    }

    async fn receive(&self) -> Result<String, CdpTransportError> {
        let dropped = || Err(CdpTransportError::Failed("the connection was lost".to_owned()));
        self.inbox.lock().await.recv().await.unwrap_or_else(dropped)
    }

    async fn close(&self) {
        let _ = self.sender.send(Err(CdpTransportError::Failed("the connection was lost".to_owned())));
    }
}

/// A new target socket for every connection, like a Metro that is there for each traffic.
fn target_sockets(refuses_network: bool) -> ConnectReactNative {
    Arc::new(move |_, _| {
        async move {
            let session: Arc<dyn CdpSession> =
                Arc::new(CdpConnection::new(FakeReactNativeTarget::new(refuses_network)));
            Ok(session)
        }
        .boxed()
    })
}

fn metro_target() -> MetroTarget {
    MetroTarget {
        id: "4a97-1".to_owned(),
        title: "com.example.network (Traffic iPhone)".to_owned(),
        description: "React Native Bridgeless [C++ connection]".to_owned(),
        app_id: Some("com.example.network".to_owned()),
        device_name: Some("Traffic iPhone".to_owned()),
        logical_device_id: Some("4a97".to_owned()),
        web_socket_debugger_url: "ws://127.0.0.1:8081/inspector/debug?device=4a97&page=1".to_owned(),
        capabilities: ReactNativeTargetCapabilities { supports_multiple_debuggers: true, native_page_reloads: true },
    }
}

fn connected_target() -> ReactNativeLocating {
    Arc::new(|_, _| {
        async {
            let target = metro_target();
            let status = ReactNativeStatus {
                state: ReactNativeInspectionState::Connected,
                metro: Some(MetroEndpoint::new(8081)),
                target: Some(ReactNativeStatusTarget {
                    id: target.id.clone(),
                    device_name: target.device_name.clone(),
                    capabilities: target.capabilities,
                    react_native_version: None,
                }),
            };
            Some(ReactNativeLocated { status, target: Some(target) })
        }
        .boxed()
    })
}

fn owner(suffix: &str) -> SessionOwnerRequest {
    SessionOwnerRequest::new(SessionClientKind::Test, "traffic-controller-tests", "tools.network.traffic", suffix, None)
        .unwrap()
}

async fn start_application(
    fixture: &Fixture,
    application_id: &str,
    traffic_id: Option<&str>,
    suffix: &str,
) -> TrailResult<NetworkTrafficState> {
    let request = NetworkTrafficStartRequest::new(application_id, traffic_id.map(str::to_owned)).unwrap();
    fixture.controller.start(&fixture.device_id, request, &owner(suffix)).await
}

#[tokio::test]
async fn a_react_native_app_with_metro_is_read_from_its_javascript_with_no_proxy_and_flows_with_bodies() {
    let fixture = Fixture::react_native("react-native", None, connected_target(), target_sockets(false));

    let started = start_application(&fixture, "com.example.network", Some("traffic-rn"), "react-native").await.unwrap();

    assert_eq!(started.source, Some(NetworkTrafficSource::Javascript));
    assert_eq!(started.lifecycle, NetworkTrafficLifecycle::Intercepting);
    assert_eq!(started.mechanism.as_deref(), Some("react-native-inspector"));
    assert_eq!(started.proxy, None);
    assert_eq!(started.ca_installed, None);
    assert_eq!(started.requires_relaunch, Some(false));
    let inspector = started.inspector.expect("the inspector");
    assert_eq!(inspector.endpoint, "127.0.0.1:8081");
    assert_eq!(inspector.target_id, "4a97-1");
    assert!(lock(&fixture.provider.configurations).is_empty());
    assert_eq!(lock(&fixture.proxy.0).starts, 0);

    let subscription = fixture.broker.subscribe(&fixture.device_id, "traffic-rn").unwrap();
    let mut kinds = Vec::new();
    let mut response_body = None;
    while kinds.len() < 3 {
        let delivery = subscription.subscriber.next().await.expect("an open stream");
        if let NetworkEventDelivery::Event(event) = delivery {
            kinds.push(event.kind);
            if event.kind == NetworkEventKind::Response {
                response_body = event.body.clone();
            }
        }
    }
    assert_eq!(kinds, [NetworkEventKind::Request, NetworkEventKind::Response, NetworkEventKind::Timing]);
    let response_body = response_body.expect("the response body");
    assert_eq!(response_body.byte_count, 11);
    assert!(response_body.reference.is_some());

    let refreshed = fixture.controller.state(&fixture.device_id).await.unwrap();
    assert_eq!(refreshed.source, Some(NetworkTrafficSource::Javascript));
    assert_eq!(refreshed.inspector.and_then(|inspector| inspector.react_native_version).as_deref(), Some("0.86.0"));

    assert!(fixture.controller.apply_condition("traffic-rn", NetworkCondition::UNLIMITED).await.is_err());

    let stopped = fixture.stop().await;
    assert_eq!(stopped.lifecycle, NetworkTrafficLifecycle::Off);
    assert_eq!(*lock(&fixture.provider.clears), 0);
    fixture.expect_no_lease();
}

#[tokio::test]
async fn picking_another_react_native_app_replaces_the_javascript_traffic_with_nothing_to_stop_on_the_device() {
    let fixture = Fixture::react_native("react-native-switch", None, connected_target(), target_sockets(false));

    let first = start_application(&fixture, APPLICATION, None, "react-native-switch").await.unwrap();
    assert_eq!(first.source, Some(NetworkTrafficSource::Javascript));

    let second = start_application(&fixture, "com.example.sample", None, "react-native-switch").await.unwrap();
    assert_eq!(second.application_id.as_deref(), Some("com.example.sample"));
    assert_eq!(second.source, Some(NetworkTrafficSource::Javascript));
    assert_ne!(second.traffic_id, first.traffic_id);
    assert_eq!(lock(&fixture.proxy.0).starts, 0);

    fixture.stop().await;
}

#[tokio::test]
async fn an_app_another_debugger_took_is_refused_and_never_moved_to_the_proxy() {
    let displaced: ReactNativeLocating = Arc::new(|_, _| {
        async {
            let status = ReactNativeStatus {
                state: ReactNativeInspectionState::Displaced,
                metro: Some(MetroEndpoint::new(8081)),
                target: None,
            };
            Some(ReactNativeLocated { status, target: None })
        }
        .boxed()
    });
    let fixture = Fixture::react_native("react-native-displaced", None, displaced, target_sockets(false));

    let error = start_application(&fixture, APPLICATION, None, "react-native-displaced").await.unwrap_err();

    assert_eq!(error.detail_value("reason"), Some("inspector_displaced"));
    assert_eq!(lock(&fixture.proxy.0).starts, 0);
    assert!(lock(&fixture.provider.configurations).is_empty());
    let state = fixture.controller.state(&fixture.device_id).await.unwrap();
    assert_eq!(state.lifecycle, NetworkTrafficLifecycle::Off);
}

#[tokio::test]
async fn a_react_native_target_that_refuses_the_network_domain_falls_back_to_the_proxy() {
    let fixture = Fixture::react_native("react-native-refused", None, connected_target(), target_sockets(true));
    let refusal = fixture.start_with_mode("auto-refused", true).await.unwrap_err();
    assert!(refusal.detail_value("reactNativeRefusal").is_some());
    assert_eq!(lock(&fixture.proxy.0).starts, 0);
    fixture.expect_no_lease();

    let started =
        start_application(&fixture, "com.example.network", Some("traffic-rn-refused"), "react-native-refused")
            .await
            .unwrap();

    assert_eq!(started.source, Some(NetworkTrafficSource::Proxy));
    assert_eq!(started.proxy.as_deref(), Some("127.0.0.1:18888"));
    assert_eq!(lock(&fixture.proxy.0).starts, 1);
    fixture.stop().await;
}

#[tokio::test]
async fn when_the_proxy_also_fails_the_error_still_says_react_native_was_refused_first() {
    let failure = TrailError::new(TrailErrorCode::CapabilityUnavailable, "The iOS hooks dylib is unavailable.");
    let fixture =
        Fixture::react_native("react-native-both-fail", Some(failure), connected_target(), target_sockets(true));

    let error = start_application(&fixture, "com.example.network", Some("traffic-rn-both"), "react-native-both-fail")
        .await
        .unwrap_err();

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert!(error.message.contains("Unsupported method 'Network.enable'"), "{}", error.message);
    assert!(error.detail_value("reactNativeRefusal").is_some());
}

#[tokio::test]
async fn android_debug_traffic_detaches_and_can_start_again_without_touching_the_proxy() {
    let fixture = Fixture::with("debug", DeviceNamespace::AndroidDevice, None);
    let state = fixture.start("debug-first").await.unwrap();
    assert!(fixture.controller.blocks_retirement());
    assert_eq!(state.source, Some(NetworkTrafficSource::Debug));
    assert_eq!(state.verified, Some(false));
    assert_eq!(state.requires_relaunch, Some(false));
    assert!(state.proxy.is_none() && state.ca_installed.is_none());
    assert!(fixture.controller.condition_state("debug-first").await.is_err());
    let mut changes = fixture.controller.changes(&fixture.device_id);
    let request = trail_network::NetworkEvent::request(
        "example",
        "2026-01-01T00:00:00Z",
        None,
        "GET",
        "https://example.com/",
        Default::default(),
        None,
    )
    .unwrap();
    lock(&fixture.provider.debugger).as_ref().unwrap().try_send(request.into()).unwrap();
    assert!(changes.next().await.is_some());
    assert_eq!(fixture.controller.state(&fixture.device_id).await.unwrap().verified, Some(true));
    let mut changes = fixture.controller.changes(&fixture.device_id);
    drop(lock(&fixture.provider.debugger).take().unwrap());
    assert!(changes.next().await.is_some());
    let disconnected = fixture.controller.state(&fixture.device_id).await.unwrap();
    assert_eq!(disconnected.verified, Some(false));
    assert_eq!(disconnected.lifecycle, NetworkTrafficLifecycle::Failed);
    assert!(!fixture.controller.blocks_retirement());
    fixture.expect_no_lease();
    fixture.start("debug-second").await.unwrap();
    assert!(fixture.controller.blocks_retirement());
    let tx = lock(&fixture.provider.debugger).take().unwrap();
    fixture.stop().await;
    assert!(tx.is_closed());
    assert_eq!(lock(&fixture.proxy.0).starts, 0);
    assert_eq!(*lock(&fixture.provider.clears), 0);
    fixture.expect_no_lease();
}

#[tokio::test]
async fn android_debug_refusal_releases_the_session_without_a_proxy_fallback() {
    let error = TrailError::new(TrailErrorCode::CapabilityUnavailable, "Open a debug build.");
    let fixture = Fixture::with("debug-refusal", DeviceNamespace::AndroidDevice, Some(error));
    assert_eq!(fixture.start("debug-refused").await.unwrap_err().code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(lock(&fixture.proxy.0).starts, 0);
    assert_eq!(fixture.controller.state(&fixture.device_id).await.unwrap().lifecycle, NetworkTrafficLifecycle::Off);
    fixture.expect_no_lease();
}

#[tokio::test]
async fn android_debug_automatic_start_never_falls_back_when_metro_disappears() {
    for namespace in [DeviceNamespace::AndroidDevice, DeviceNamespace::AndroidEmulator] {
        let fixture = Fixture::with("metro-only", namespace, None);
        let error = fixture.start_with_mode("auto", true).await.unwrap_err();
        assert_eq!(error.detail_value("reason"), Some("javascript_unavailable"));
        assert!(lock(&fixture.provider.debugger).is_none());
        assert_eq!(lock(&fixture.proxy.0).starts, 0);
        fixture.expect_no_lease();
        fixture.start("manual").await.unwrap();
        fixture.stop().await;
    }
}

#[tokio::test]
async fn ios_http_automatic_start_never_opens_diagnostics_or_proxy() {
    let fixture = Fixture::with("auto", DeviceNamespace::IosDevice, None);
    let mut request = NetworkTrafficStartRequest::new(APPLICATION, None).unwrap();
    request.javascript_only = true;
    let error = fixture.controller.start(&fixture.device_id, request, &owner("automatic")).await.unwrap_err();
    assert_eq!(error.detail_value("reason"), Some("javascript_unavailable"));
    assert_eq!(lock(&fixture.proxy.0).starts, 0);
    assert!(lock(&fixture.provider.inspections).is_empty());
    fixture.expect_no_lease();
}

#[tokio::test]
async fn ios_http_prefers_metro_even_when_manually_started() {
    let fixture = Fixture::build("metro", DeviceNamespace::IosDevice, None, connected_target(), target_sockets(false));
    let state = start_application(&fixture, "com.example.network", None, "metro").await.unwrap();
    assert_eq!(state.source, Some(NetworkTrafficSource::Javascript));
    assert!(lock(&fixture.provider.inspections).is_empty());
    fixture.stop().await;
}

#[tokio::test]
async fn ios_http_verifies_the_first_exchange_and_closes_on_failure() {
    let fixture = Fixture::with("read", DeviceNamespace::IosDevice, None);
    let state = fixture.start("archive").await.unwrap();
    assert_eq!(
        (state.source, state.verified, state.proxy, state.ca_installed),
        (Some(NetworkTrafficSource::Debug), Some(false), None, None)
    );
    assert_eq!(lock(&fixture.proxy.0).starts, 0);
    assert_eq!(fixture.controller.condition_state("archive").await.unwrap_err().detail_value("source"), Some("debug"));
    let subscription = fixture.broker.subscribe(&fixture.device_id, "archive").unwrap();
    let reader = lock(&fixture.provider.inspections)[0].1.clone();
    reader.read.open();
    for expected in [NetworkEventKind::Request, NetworkEventKind::Response] {
        let Some(NetworkEventDelivery::Event(event)) = subscription.subscriber.next().await else { panic!() };
        assert_eq!(event.kind, expected);
    }
    assert_eq!(fixture.controller.state(&fixture.device_id).await.unwrap().verified, Some(true));
    reader.end.open();
    assert_eq!(
        subscription.subscriber.next().await,
        Some(NetworkEventDelivery::Closed(NetworkEventStreamCloseReason::Invalidated))
    );
    let state = fixture.controller.state(&fixture.device_id).await.unwrap();
    assert_eq!(
        (state.lifecycle, state.reason.as_deref()),
        (NetworkTrafficLifecycle::Failed, Some("ios_http_disconnected"))
    );
    assert_eq!(*lock(&reader.stops), 1);
    let har: Value = serde_json::from_slice(&fixture.controller.export_har("archive").await.unwrap()).unwrap();
    let entries = har["log"]["entries"].as_array().unwrap();
    assert_eq!(entries.len(), 1);
    assert_eq!(entries[0]["request"]["url"], "https://example.com/path");
    assert_eq!(entries[0]["response"]["status"], 200);
    assert!(!har.to_string().contains("private"));
    assert_eq!(fixture.start("retry").await.unwrap().verified, Some(false));
    fixture.stop().await;
    assert_eq!(*lock(&reader.stops), 1);
    fixture.expect_no_lease();
}

#[tokio::test]
async fn ios_http_switch_and_shutdown_stop_each_recording_once() {
    let fixture = Fixture::with("switch", DeviceNamespace::IosDevice, None);
    fixture.start("first").await.unwrap();
    start_application(&fixture, "com.example.second", None, "switch").await.unwrap();
    let readers = lock(&fixture.provider.inspections).clone();
    assert_eq!(readers[0].0, APPLICATION);
    assert_eq!(readers[1].0, "com.example.second");
    assert_eq!(*lock(&readers[0].1.stops), 1);
    assert_eq!(*lock(&readers[1].1.stops), 0);
    fixture.controller.shutdown().await;
    assert_eq!(*lock(&readers[1].1.stops), 1);
    fixture.expect_no_lease();
}

#[tokio::test]
async fn ios_http_stop_during_start_rolls_back_the_reader() {
    let fixture = Arc::new(Fixture::with("race", DeviceNamespace::IosDevice, None));
    fixture.provider.opening.close();
    let opening = fixture.clone();
    let task = tokio::spawn(async move { opening.start("race").await });
    fixture.provider.opening.wait_for_arrivals(1).await;
    let mut changes = fixture.controller.changes(&fixture.device_id);
    let stopping = fixture.clone();
    let stop = tokio::spawn(async move { stopping.stop().await });
    changes.next().await.unwrap();
    fixture.provider.opening.open();
    assert_eq!(task.await.unwrap().unwrap_err().code, TrailErrorCode::Cancelled);
    assert_eq!(stop.await.unwrap().lifecycle, NetworkTrafficLifecycle::Off);
    assert_eq!(*lock(&lock(&fixture.provider.inspections)[0].1.stops), 1);
    fixture.expect_no_lease();
}

#[tokio::test]
async fn ios_http_unconfirmed_stop_is_reported() {
    let fixture = Fixture::with("pending", DeviceNamespace::IosDevice, None);
    fixture.start("first").await.unwrap();
    let reader = lock(&fixture.provider.inspections)[0].1.clone();
    *lock(&reader.fail_stop) = true;
    assert_eq!(fixture.stop().await.reason.as_deref(), Some("ios_http_cleanup_pending"));
    fixture.expect_no_lease();
}

#[tokio::test]
async fn ios_http_left_on_by_a_lost_device_is_pending_only_until_it_is_turned_off() {
    let fixture = Fixture::with("lost", DeviceNamespace::IosDevice, None);
    fixture.start("first").await.unwrap();
    let reader = lock(&fixture.provider.inspections)[0].1.clone();
    *lock(&reader.fail_stop) = true;
    let mut changes = fixture.controller.changes(&fixture.device_id);
    reader.read.open();
    reader.end.open();
    let reason = async |changes: &mut trail_base::EventStream<()>, expected: &str| {
        while fixture.controller.state(&fixture.device_id).await.unwrap().reason.as_deref() != Some(expected) {
            changes.next().await.unwrap();
        }
    };
    reason(&mut changes, "ios_http_cleanup_pending").await;
    reader.recovered.notify_one();
    reason(&mut changes, "ios_http_disconnected").await;
    // The first start after it goes through.
    assert_eq!(fixture.start("second").await.unwrap().lifecycle, NetworkTrafficLifecycle::Intercepting);
    fixture.stop().await;
    fixture.expect_no_lease();
}

#[tokio::test]
async fn ios_http_cancelling_the_start_request_stops_before_observing() {
    let fixture = Arc::new(Fixture::with("cancel", DeviceNamespace::IosDevice, None));
    fixture.provider.opening.close();
    let opening = fixture.clone();
    let task = tokio::spawn(async move { opening.start("cancel").await });
    fixture.provider.opening.wait_for_arrivals(1).await;
    let mut changes = fixture.controller.changes(&fixture.device_id);
    task.abort();
    assert!(task.await.unwrap_err().is_cancelled());
    fixture.provider.opening.open();
    changes.next().await.unwrap();
    let reader = lock(&fixture.provider.inspections)[0].1.clone();
    assert_eq!(reader.read.arrivals(), 0);
    assert_eq!(*lock(&reader.stops), 1);
    assert_eq!(fixture.controller.state(&fixture.device_id).await.unwrap().lifecycle, NetworkTrafficLifecycle::Off);
    fixture.expect_no_lease();
}

#[tokio::test]
async fn ios_http_generation_change_stops_without_restarting_the_reader() {
    let fixture = Fixture::with("replacement", DeviceNamespace::IosDevice, None);
    let first = fixture.start("original").await.unwrap();
    let subscription = fixture.broker.subscribe(&fixture.device_id, "original").unwrap();
    let reader = lock(&fixture.provider.inspections)[0].1.clone();
    reader.read.wait_for_arrivals(1).await;
    let gone = TrailError::new(TrailErrorCode::RunnerUnavailable, "Connection lost.").retryable(true);
    fixture.adapter.set_fault(Some(FakeStageFault::once(gone)), FakeSessionStage::Ping);
    let next = fixture.runtime.open_session(&fixture.device_id, &owner("new")).await.unwrap();
    assert_ne!(Some(next.snapshot.generation), first.generation);
    assert_eq!(
        subscription.subscriber.next().await,
        Some(NetworkEventDelivery::Closed(NetworkEventStreamCloseReason::Invalidated))
    );
    assert_eq!(*lock(&reader.stops), 1);
    assert_eq!(lock(&fixture.provider.inspections).len(), 1);
    assert_eq!(fixture.controller.state(&fixture.device_id).await.unwrap().lifecycle, NetworkTrafficLifecycle::Failed);
    next.handle.close();
    fixture.stop().await;
    fixture.expect_no_lease();
}
