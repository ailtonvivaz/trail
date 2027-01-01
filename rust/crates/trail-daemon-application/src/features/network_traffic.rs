//! One network source per device, holding the Session it reads through.
mod instance;
use instance::AppTraffic;

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use futures_util::FutureExt;
use futures_util::future::BoxFuture;
use tokio::sync::watch;
use trail_base::{
    ChangeSignal, DeviceId, DeviceNamespace, EventStream, SharedClock, TrailError, TrailErrorCode, TrailResult,
};
use trail_daemon_runtime::{ConnectReactNative, DaemonRuntimeService};
use trail_daemon_services::OpenedSession;
use trail_host::DaemonSecureFile;
use trail_host::paths::TrailPaths;
use trail_logging::{Area, LogValue, Logger};
use trail_network::{
    DebugTraffic, NetworkBodyReference, NetworkCondition, NetworkConditionRuntimeState, NetworkConditionState,
    NetworkEvent, NetworkEventBroker, NetworkEventStreamCloseReason, NetworkProxyCertificateAuthorityStore,
    NetworkProxyConfiguration, NetworkProxyDroppedEventSink, NetworkProxyEventPump, NetworkProxyEventSink,
    NetworkProxyProbeRequest, NetworkProxyServer, NetworkProxyServerConfiguration, NetworkProxyServerEndpoint,
    NetworkProxyServerProbe, NetworkTrafficArtifactError, NetworkTrafficArtifactRegistry, NetworkTrafficArtifactStore,
    NetworkTrafficInspector, NetworkTrafficLifecycle, NetworkTrafficSource, NetworkTrafficStartRequest,
    NetworkTrafficState, ReactNativeTrafficSource, ReactNativeTrafficSourceConfiguration, ReactNativeTrafficStatus,
};
use trail_react_native::{CdpError, ReactNativeInspectionState, ReactNativeInspectorError, ReactNativeLocated};
use trail_runtime::SessionOwnerRequest;
use trail_session::{DeviceSessionAccess, SessionGenerationEvent};

use crate::{DaemonFeature, DeviceTransition, ShutdownStage};

static LOG: Logger = Logger::new(Area::Daemon, "network-traffic");
static EVENTS_LOG: Logger = Logger::new(Area::Daemon, "network-traffic.events");

const REACT_NATIVE_MECHANISM: &str = "react-native-inspector";
/// The reserved address the Android Emulator routes to the host's loopback.
const ANDROID_EMULATOR_HOST: &str = "10.0.2.2";

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every critical section here leaves the state whole even if it panics.
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// The host side of one proxy traffic.
#[async_trait]
pub trait NetworkProxyServing: Send + Sync {
    async fn start(&self) -> TrailResult<NetworkProxyServerEndpoint>;
    fn probe(&self) -> NetworkProxyServerProbe;
    fn apply_network_condition(&self, condition: NetworkCondition) -> TrailResult<NetworkConditionRuntimeState>;
    fn clear_network_condition(&self) -> TrailResult<NetworkConditionRuntimeState>;
    fn current_network_condition(&self) -> TrailResult<NetworkConditionRuntimeState>;
    fn reconcile_network_condition(&self) -> TrailResult<NetworkConditionRuntimeState>;
    async fn stop(&self);
}

#[async_trait]
impl NetworkProxyServing for NetworkProxyServer {
    async fn start(&self) -> TrailResult<NetworkProxyServerEndpoint> {
        NetworkProxyServer::start(self).await.map_err(|error| internal(error.to_string()))
    }

    fn probe(&self) -> NetworkProxyServerProbe {
        NetworkProxyServer::probe(self)
    }

    fn apply_network_condition(&self, condition: NetworkCondition) -> TrailResult<NetworkConditionRuntimeState> {
        NetworkProxyServer::apply_network_condition(self, condition)
    }

    fn clear_network_condition(&self) -> TrailResult<NetworkConditionRuntimeState> {
        NetworkProxyServer::clear_network_condition(self)
    }

    fn current_network_condition(&self) -> TrailResult<NetworkConditionRuntimeState> {
        NetworkProxyServer::current_network_condition(self)
    }

    fn reconcile_network_condition(&self) -> TrailResult<NetworkConditionRuntimeState> {
        NetworkProxyServer::reconcile_network_condition(self)
    }

    async fn stop(&self) {
        NetworkProxyServer::stop(self).await;
    }
}

/// Builds the proxy of one traffic from where its events go and where its bodies are kept.
pub type NetworkProxyFactory = Arc<
    dyn Fn(
            NetworkProxyEventSink,
            NetworkProxyDroppedEventSink,
            Arc<NetworkTrafficArtifactStore>,
        ) -> BoxFuture<'static, TrailResult<Arc<dyn NetworkProxyServing>>>
        + Send
        + Sync,
>;

/// Finds an application's React Native inspector for a Session, or `None` when Trail cannot tell.
pub type ReactNativeLocating =
    Arc<dyn Fn(String, DeviceSessionAccess) -> BoxFuture<'static, Option<ReactNativeLocated>> + Send + Sync>;

/// What a controller is built from; `new` gives the production values.
pub struct NetworkTrafficConfiguration {
    pub runtime: Arc<DaemonRuntimeService>,
    pub broker: Arc<NetworkEventBroker>,
    pub data_directory: PathBuf,
    pub proxy_factory: NetworkProxyFactory,
    pub locate_react_native: ReactNativeLocating,
    pub connect_react_native: ConnectReactNative,
    pub clock: SharedClock,
}

impl NetworkTrafficConfiguration {
    pub fn new(
        runtime: Arc<DaemonRuntimeService>,
        broker: Arc<NetworkEventBroker>,
        data_directory: PathBuf,
        clock: SharedClock,
    ) -> Self {
        let authority_store =
            Arc::new(NetworkProxyCertificateAuthorityStore::new(certificate_directory(&data_directory)));
        let proxy_factory: NetworkProxyFactory = Arc::new(move |event_sink, dropped_event_sink, artifact_store| {
            let authority_store = authority_store.clone();
            async move {
                let authority =
                    off_thread(move || authority_store.load()).await?.map_err(|error| internal(error.to_string()))?;
                let mut configuration = NetworkProxyServerConfiguration::new(authority, event_sink);
                configuration.dropped_event_sink = dropped_event_sink;
                configuration.artifact_store = Some(artifact_store);
                let server = NetworkProxyServer::new(configuration).map_err(|error| internal(error.to_string()))?;
                Ok(Arc::new(server) as Arc<dyn NetworkProxyServing>)
            }
            .boxed()
        });
        let inspector = runtime.react_native_inspector().clone();
        let locating = inspector.clone();
        let locate_react_native: ReactNativeLocating = Arc::new(move |application_id, access| {
            let inspector = locating.clone();
            async move {
                match inspector.locate(&application_id, &access).await {
                    Ok(located) => Some(located),
                    Err(error) => {
                        // A platform without React Native support, or a host tool failure.
                        LOG.debug("React Native network lookup failed", &[("error", LogValue::error(&error))]);
                        None
                    }
                }
            }
            .boxed()
        });
        Self {
            connect_react_native: inspector.connecting(),
            runtime,
            broker,
            data_directory,
            proxy_factory,
            locate_react_native,
            clock,
        }
    }
}

fn certificate_directory(data_directory: &std::path::Path) -> PathBuf {
    TrailPaths::new(data_directory).certificate_authority().join("network-proxy")
}

#[derive(Clone, Copy)]
pub(crate) enum ConditionAction {
    Apply(NetworkCondition),
    Clear,
    Reconcile,
    Read,
}

/// Metro takes precedence. Both app-scoped readers report `debug` on the wire.
/// JDWP detaches on drop, while an HTTP archive needs a stop receipt.
#[derive(Clone)]
enum TrafficSource {
    Jdwp(Arc<JdwpTraffic>),
    Proxy(Arc<dyn NetworkProxyServing>),
    ReactNative(Arc<ReactNativeTrafficSource>),
    Debug(Arc<Inspection>),
    Instance(Arc<AppTraffic>),
}

struct JdwpTraffic {
    observed: Arc<std::sync::atomic::AtomicBool>,
    cancel: tokio_util::sync::CancellationToken,
    task: tokio::sync::Mutex<Option<tokio::task::JoinHandle<()>>>,
}

impl Drop for JdwpTraffic {
    fn drop(&mut self) {
        self.cancel.cancel();
    }
}

#[derive(Clone)]
struct ActiveTraffic {
    state: NetworkTrafficState,
    opened: Arc<OpenedSession>,
    source: TrafficSource,
}

#[derive(Clone)]
enum Entry {
    Transition(NetworkTrafficState),
    Active(ActiveTraffic),
}

impl Entry {
    fn debugger_disconnected(&self) -> bool {
        let Self::Active(traffic) = self else { return false };
        matches!(&traffic.source, TrafficSource::Jdwp(source) if source.cancel.is_cancelled())
    }

    fn state(&self) -> &NetworkTrafficState {
        match self {
            Self::Transition(state) => state,
            Self::Active(traffic) => &traffic.state,
        }
    }
}

#[derive(Default)]
struct State {
    entries: HashMap<DeviceId, Entry>,
    closing: bool,
    termination_requests: HashSet<DeviceId>,
}

/// What a start has set up so far, to be taken down if it fails.
#[derive(Default)]
struct Attempt {
    opened: Option<Arc<OpenedSession>>,
    proxy: Option<Arc<dyn NetworkProxyServing>>,
    react_native: Option<Arc<ReactNativeTrafficSource>>,
    react_native_refusal: Option<String>,
    inspection: Option<Arc<Inspection>>,
    start_receipt: Option<watch::Receiver<bool>>,
    broker_activated: bool,
    guest_configured: bool,
}

pub struct DaemonNetworkTrafficController {
    configuration: NetworkTrafficConfiguration,
    artifacts: Arc<NetworkTrafficArtifactRegistry>,
    state: Mutex<State>,
    /// Bumped after every change of `state`, for those waiting for a transition to end.
    changed: watch::Sender<u64>,
    signal: ChangeSignal<DeviceId>,
}

/// Everything a reader of the state sees except the open connection count.
pub fn materially_differs(old: Option<&NetworkTrafficState>, new: Option<&NetworkTrafficState>) -> bool {
    let (Some(old), Some(new)) = (old, new) else { return old.is_some() != new.is_some() };
    let mut comparable = old.clone();
    comparable.open_connection_count = new.open_connection_count;
    comparable != *new
}

impl DaemonNetworkTrafficController {
    pub fn new(configuration: NetworkTrafficConfiguration) -> Arc<Self> {
        let directory = TrailPaths::new(&configuration.data_directory).network_traffic();
        Arc::new(Self {
            artifacts: Arc::new(NetworkTrafficArtifactRegistry::new(directory)),
            configuration,
            state: Mutex::default(),
            changed: watch::Sender::new(0),
            signal: ChangeSignal::new(),
        })
    }

    /// A disconnected debugger retains the last failure for the inspector, but has already
    /// released its device. Starting and stopping still own their work until cleanup finishes.
    pub fn blocks_retirement(&self) -> bool {
        lock(&self.state).entries.values().any(|entry| !entry.debugger_disconnected())
    }

    /// Signals when the device's traffic state changes (start, stop, a lifecycle or attachment
    /// change, the JavaScript inspector connecting or losing its socket). Open connection counts
    /// are not signaled: they move with every request and are read on the observer's safety
    /// interval.
    pub fn changes(&self, device_id: &DeviceId) -> EventStream<()> {
        self.signal.changes(Some(device_id.clone()))
    }

    /// Changes the state under the lock, then tells the device's observers and the waiters.
    fn change<T>(&self, device_id: &DeviceId, change: impl FnOnce(&mut State) -> T) -> T {
        let (result, differs) = {
            let mut state = lock(&self.state);
            let before = state.entries.get(device_id).map(|entry| entry.state().clone());
            let result = change(&mut state);
            let differs = materially_differs(before.as_ref(), state.entries.get(device_id).map(Entry::state));
            (result, differs)
        };
        if differs {
            self.signal.notify(device_id);
        }
        self.changed.send_modify(|version| *version = version.wrapping_add(1));
        result
    }

    fn remove(&self, device_id: &DeviceId) {
        self.change(device_id, |state| {
            state.entries.remove(device_id);
            state.termination_requests.remove(device_id);
        });
    }

    async fn wait_until(&self, settled: impl Fn(&State) -> bool) {
        let mut changed = self.changed.subscribe();
        loop {
            if settled(&lock(&self.state)) {
                return;
            }
            // The sender lives as long as the controller this borrows.
            if changed.changed().await.is_err() {
                return;
            }
        }
    }

    /// Runs to its end even when the request that asked for it goes away.
    pub async fn start(
        self: &Arc<Self>,
        device_id: &DeviceId,
        request: NetworkTrafficStartRequest,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<NetworkTrafficState> {
        let (controller, device_id, owner) = (self.clone(), device_id.clone(), owner.clone());
        let (receipt, waiting) = watch::channel(false);
        let result =
            detached(async move { controller.start_traffic(&device_id, &request, &owner, waiting).await }).await?;
        receipt.send_replace(result.is_ok());
        result
    }

    async fn start_traffic(
        self: &Arc<Self>,
        device_id: &DeviceId,
        request: &NetworkTrafficStartRequest,
        owner: &SessionOwnerRequest,
        waiting: watch::Receiver<bool>,
    ) -> TrailResult<NetworkTrafficState> {
        let traffic_id = request.traffic_id.clone().unwrap_or_else(|| uuid::Uuid::new_v4().to_string());
        enum Admission {
            Admitted,
            Refresh(ActiveTraffic),
            Replace(ActiveTraffic),
        }
        loop {
            let admission = self.change(device_id, |state| -> TrailResult<Admission> {
                if state.closing {
                    return Err(unavailable());
                }
                if let Some(existing) = state.entries.get(device_id) {
                    if let Entry::Active(traffic) = existing {
                        if request.javascript_only && !matches!(traffic.source, TrafficSource::ReactNative(_)) {
                            if !matches!(traffic.source, TrafficSource::Debug(_)) {
                                return Err(TrailError::new(
                                    TrailErrorCode::ClaimConflict,
                                    "Network inspection is already active.",
                                ));
                            }
                            return Err(javascript_unavailable());
                        }
                        if let TrafficSource::Debug(source) = &traffic.source
                            && (source.failed()
                                || traffic.state.application_id.as_deref() != Some(&request.application_id))
                        {
                            return Ok(Admission::Replace(traffic.clone()));
                        }
                        if existing.debugger_disconnected() {
                            return Ok(Admission::Replace(traffic.clone()));
                        }
                        if traffic.state.application_id.as_deref() == Some(request.application_id.as_str())
                            && (request.traffic_id.is_none() || request.traffic_id == traffic.state.traffic_id)
                        {
                            return Ok(Admission::Refresh(traffic.clone()));
                        }
                        // App-scoped readers leave no device settings to restore. A proxy
                        // must be stopped explicitly before switching applications.
                        if matches!(traffic.source, TrafficSource::ReactNative(_) | TrafficSource::Jdwp(_))
                            && request.traffic_id.is_none()
                        {
                            return Ok(Admission::Replace(traffic.clone()));
                        }
                    }
                    return Err(TrailError::new(
                        TrailErrorCode::ClaimConflict,
                        "A Network traffic already owns this device.",
                    )
                    .detail("deviceId", device_id.as_str()));
                }
                if state.entries.values().any(|entry| entry.state().traffic_id.as_deref() == Some(&traffic_id)) {
                    return Err(TrailError::new(
                        TrailErrorCode::ClaimConflict,
                        "A Network traffic ID is already active.",
                    )
                    .detail("trafficId", &traffic_id));
                }
                let mut starting = NetworkTrafficState::new(device_id.clone(), NetworkTrafficLifecycle::Starting);
                starting.traffic_id = Some(traffic_id.clone());
                starting.application_id = Some(request.application_id.clone());
                state.entries.insert(device_id.clone(), Entry::Transition(starting));
                Ok(Admission::Admitted)
            })?;
            match admission {
                Admission::Admitted => break,
                Admission::Refresh(traffic) => return self.refresh(&traffic).await,
                Admission::Replace(traffic) => {
                    LOG.debug(
                        "App network inspection replaced",
                        &[
                            ("previous.app", LogValue::hash(traffic.state.application_id.unwrap_or_default())),
                            ("app", LogValue::hash(&request.application_id)),
                        ],
                    );
                    if self.stop_traffic(device_id).await.reason.as_deref() == Some(CLEANUP_PENDING) {
                        return Err(cleanup_pending());
                    }
                }
            }
        }

        let mut attempt = Attempt { start_receipt: Some(waiting), ..Attempt::default() };
        match self.attach(device_id, &traffic_id, request, owner, &mut attempt).await {
            Ok(state) => Ok(state),
            Err(error) => {
                let refusal =
                    attempt.react_native_refusal.take().filter(|_| device_id.namespace() != DeviceNamespace::IosDevice);
                let inspection = attempt.inspection.clone();
                self.roll_back(device_id, &traffic_id, attempt).await;
                if inspection.is_some_and(|source| *source.status.borrow() == InspectionStatus::Ended(false)) {
                    return Err(cleanup_pending());
                }
                // The app is React Native but refused its JavaScript network: say so, or the
                // proxy's own failure would hide why Trail did not read through Metro.
                Err(match refusal {
                    Some(refusal) => {
                        let mut error = error;
                        error
                            .message
                            .push_str(&format!(" React Native network through Metro was refused first: {refusal}"));
                        error.detail("reactNativeRefusal", refusal)
                    }
                    None => error,
                })
            }
        }
    }

    async fn attach(
        self: &Arc<Self>,
        device_id: &DeviceId,
        traffic_id: &str,
        request: &NetworkTrafficStartRequest,
        owner: &SessionOwnerRequest,
        attempt: &mut Attempt,
    ) -> TrailResult<NetworkTrafficState> {
        let application_id = request.application_id.as_str();
        let store = {
            let (artifacts, traffic_id) = (self.artifacts.clone(), traffic_id.to_owned());
            off_thread(move || artifacts.open_traffic(&traffic_id)).await?.map_err(artifact_error)?
        };
        let runtime = &self.configuration.runtime;
        let mut opened = Arc::new(runtime.open_session(device_id, owner).await?);
        attempt.opened = Some(opened.clone());
        self.require_open(device_id)?;

        self.configuration.broker.activate(device_id, traffic_id)?;
        attempt.broker_activated = true;
        let (event_sink, dropped_sink) = self.sinks(device_id, traffic_id);

        if let Some(state) = self
            .attach_react_native(
                device_id,
                traffic_id,
                application_id,
                &opened,
                store.clone(),
                event_sink.clone(),
                dropped_sink.clone(),
                attempt,
            )
            .await?
        {
            return Ok(state);
        }

        self.require_open(device_id)?;
        if request.javascript_only {
            return Err(javascript_unavailable());
        }

        // Only a development build with a verified, instance-bound Metro
        // target can use the JavaScript source above. Never install a proxy
        // or certificate when the native HTTP reader is all the app offers.
        if device_id.is_instance() {
            return self.attach_instance(device_id, traffic_id, application_id, opened, store).await;
        }

        if device_id.namespace() == DeviceNamespace::IosDevice {
            let receipt = attempt.start_receipt.take().ok_or_else(unavailable)?;
            let cancelled = || TrailError::new(TrailErrorCode::Cancelled, "HTTP inspection was cancelled.");
            if receipt.has_changed().is_err() {
                return Err(cancelled());
            }
            let generations = runtime.session_generations(device_id);
            let reader = runtime.inspect_http_using(opened.handle.access(), application_id).await?;
            if receipt.has_changed().is_err() {
                reader.stop().await.map_err(|_| cleanup_pending())?;
                return Err(cancelled());
            }
            let pump = NetworkProxyEventPump::new(
                NetworkProxyEventPump::DEFAULT_MAXIMUM_EVENTS,
                NetworkProxyEventPump::DEFAULT_MAXIMUM_BYTES,
                Some(store),
                event_sink,
                dropped_sink,
            );
            let mut state =
                opened_state(device_id, NetworkTrafficLifecycle::Intercepting, traffic_id, application_id, &opened);
            state.source = Some(NetworkTrafficSource::Debug);
            state.mechanism = Some("ios-http-archive".into());
            state.requires_relaunch = Some(false);
            state.verified = Some(false);
            let source = Inspection::run(
                reader,
                receipt,
                pump,
                generations,
                opened.clone(),
                self.signal.clone(),
                self.configuration.broker.clone(),
                device_id.clone(),
                traffic_id.to_owned(),
            );
            attempt.inspection = Some(source.clone());
            self.publish(
                device_id,
                ActiveTraffic { state: state.clone(), opened, source: TrafficSource::Debug(source) },
            )?;
            return Ok(state);
        }

        if device_id.namespace() == DeviceNamespace::AndroidDevice
            || (device_id.namespace() == DeviceNamespace::AndroidEmulator
                && cfg!(debug_assertions)
                && std::env::var_os("TRAIL_ANDROID_DEBUG_NETWORK").is_some())
        {
            let pump = NetworkProxyEventPump::new(
                NetworkProxyEventPump::DEFAULT_MAXIMUM_EVENTS,
                NetworkProxyEventPump::DEFAULT_MAXIMUM_BYTES,
                Some(store),
                event_sink,
                dropped_sink,
            );
            let observed = Arc::new(std::sync::atomic::AtomicBool::new(false));
            let offer = {
                let (seen, signal, device, send) =
                    (observed.clone(), self.signal.clone(), device_id.clone(), pump.offer_function());
                Arc::new(move |observation| {
                    send(observation);
                    if !seen.swap(true, std::sync::atomic::Ordering::AcqRel) {
                        signal.notify(&device);
                    }
                })
            };
            let reader = runtime.debug_traffic_using(opened.handle.access(), application_id, offer).await?;
            let cancel = tokio_util::sync::CancellationToken::new();
            let token = cancel.clone();
            let (signal, device) = (self.signal.clone(), device_id.clone());
            let (broker, id, session) = (self.configuration.broker.clone(), traffic_id.to_owned(), opened.clone());
            let task = tokio::spawn(async move {
                let disconnected = tokio::select! {
                    biased;
                    () = token.cancelled() => false,
                    () = reader => true,
                };
                pump.finish().await;
                if disconnected {
                    token.cancel();
                    broker.close_traffic(&device, &id, NetworkEventStreamCloseReason::Disconnected);
                    session.handle.close();
                    signal.notify(&device);
                }
            });
            let source = TrafficSource::Jdwp(Arc::new(JdwpTraffic {
                observed,
                cancel,
                task: tokio::sync::Mutex::new(Some(task)),
            }));
            let mut state =
                opened_state(device_id, NetworkTrafficLifecycle::Intercepting, traffic_id, application_id, &opened);
            state.mechanism = Some("android-jdwp-http-url-connection".to_owned());
            state.source = Some(NetworkTrafficSource::Debug);
            state.requires_relaunch = Some(false);
            state.verified = Some(false);
            self.publish(device_id, ActiveTraffic { state: state.clone(), opened, source })?;
            return Ok(state);
        }

        if runtime.prepare_network_proxy_using(opened.handle.access()).await? {
            opened.handle.close();
            opened = Arc::new(runtime.open_session(device_id, owner).await?);
            attempt.opened = Some(opened.clone());
        }

        let proxy = (self.configuration.proxy_factory)(event_sink, dropped_sink, store).await?;
        attempt.proxy = Some(proxy.clone());
        let endpoint = proxy.start().await?;
        self.require_open(device_id)?;

        let certificate_path = self.persist_certificate(&endpoint.certificate_authority_pem).await?;
        let guest_host = match device_id.namespace() {
            DeviceNamespace::AndroidEmulator => ANDROID_EMULATOR_HOST.to_owned(),
            // The Simulator shares the host's network. Physical devices never reach the proxy.
            _ => endpoint.host.clone(),
        };
        let configuration = NetworkProxyConfiguration::new(
            guest_host,
            i64::from(endpoint.port),
            Some(certificate_path.to_string_lossy().into_owned()),
            traffic_id,
            application_id,
        )?;
        let configured = runtime.configure_network_proxy_using(opened.handle.access(), &configuration).await?;
        attempt.guest_configured = true;

        let lifecycle = if configured.requires_relaunch {
            NetworkTrafficLifecycle::ReattachRequired
        } else {
            NetworkTrafficLifecycle::Intercepting
        };
        let mut state = opened_state(device_id, lifecycle, traffic_id, application_id, &opened);
        state.proxy = Some(configured.proxy);
        state.mechanism = Some(configured.mechanism);
        state.ca_installed = Some(configured.ca_installed);
        state.requires_relaunch = Some(configured.requires_relaunch);
        state.verified = configured.requires_relaunch.then_some(false);
        state.reason = configured.requires_relaunch.then(|| "network-app-relaunch-required".to_owned());
        state.source = Some(NetworkTrafficSource::Proxy);
        self.publish(device_id, ActiveTraffic { state: state.clone(), opened, source: TrafficSource::Proxy(proxy) })?;
        Ok(state)
    }

    fn sinks(&self, device_id: &DeviceId, traffic_id: &str) -> (NetworkProxyEventSink, NetworkProxyDroppedEventSink) {
        let (broker, device, traffic) = (self.configuration.broker.clone(), device_id.clone(), traffic_id.to_owned());
        let event_sink: NetworkProxyEventSink = Arc::new(move |event: NetworkEvent| {
            if let Err(error) = broker.publish(&event, &device, &traffic) {
                EVENTS_LOG.debug(
                    "Network traffic event could not be published",
                    &[("traffic", LogValue::id(&traffic)), ("error", LogValue::error(&error))],
                );
            }
            async {}.boxed()
        });
        let (broker, device, traffic) = (self.configuration.broker.clone(), device_id.clone(), traffic_id.to_owned());
        let dropped_sink: NetworkProxyDroppedEventSink = Arc::new(move |count| {
            broker.publish_dropped(i64::try_from(count).unwrap_or(i64::MAX), &device, &traffic);
            async {}.boxed()
        });
        (event_sink, dropped_sink)
    }

    /// Starts the JavaScript source when the app is React Native in Debug with a reachable Metro;
    /// `None` falls back to the app's native events or the device's proxy.
    #[allow(clippy::too_many_arguments)]
    async fn attach_react_native(
        &self,
        device_id: &DeviceId,
        traffic_id: &str,
        application_id: &str,
        opened: &Arc<OpenedSession>,
        store: Arc<NetworkTrafficArtifactStore>,
        event_sink: NetworkProxyEventSink,
        dropped_sink: NetworkProxyDroppedEventSink,
        attempt: &mut Attempt,
    ) -> TrailResult<Option<NetworkTrafficState>> {
        let access = opened.handle.access().clone();
        let locate = self.configuration.locate_react_native.clone();
        let Some(located) = locate(application_id.to_owned(), access.clone()).await else { return Ok(None) };
        // Another debugger took the app: its traffic is still JavaScript, waiting for Reconnect.
        // The proxy would change the device for an app Trail reads from Metro.
        if located.status.state == ReactNativeInspectionState::Displaced {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Another debugger took this app's JavaScript; reconnect to read its traffic.",
            )
            .detail("applicationId", application_id)
            .detail("reason", "inspector_displaced"));
        }
        let (ReactNativeInspectionState::Connected, Some(target), Some(endpoint)) =
            (located.status.state, located.target, located.status.metro)
        else {
            return Ok(None);
        };
        let target_id = target.id.clone();
        let relocate = {
            let (locate, application_id) = (locate.clone(), application_id.to_owned());
            Arc::new(move || {
                let found = locate(application_id.clone(), access.clone());
                async move {
                    let again = found.await?;
                    match (again.status.state, again.target, again.status.metro) {
                        (ReactNativeInspectionState::Connected, Some(target), Some(endpoint)) => {
                            Some((target, endpoint))
                        }
                        _ => None,
                    }
                }
                .boxed()
            })
        };
        let source = Arc::new(ReactNativeTrafficSource::new(ReactNativeTrafficSourceConfiguration {
            target,
            endpoint,
            artifact_store: Some(store),
            event_sink,
            dropped_sink,
            connect: self.configuration.connect_react_native.clone(),
            relocate,
            reconnect_delays: ReactNativeTrafficSourceConfiguration::default_reconnect_delays(),
            clock: self.configuration.clock.clone(),
        }));
        // The inspector connecting or losing its socket changes what the topics read.
        let (signal, device) = (self.signal.clone(), device_id.clone());
        source.observe_status_changes(Arc::new(move || signal.notify(&device)));
        if let Err(error) = source.start().await {
            LOG.debug(
                "React Native network could not attach to the app",
                &[
                    ("traffic", LogValue::id(traffic_id)),
                    ("target", LogValue::id(&target_id)),
                    ("error", LogValue::error(&error)),
                ],
            );
            source.stop().await;
            let refusal = match error {
                ReactNativeInspectorError::Cdp(CdpError::Remote { message, .. }) => message,
                other => other.to_string(),
            };
            attempt.react_native_refusal = Some(refusal.chars().take(256).collect());
            return Ok(None);
        }
        attempt.react_native = Some(source.clone());
        let mut state =
            opened_state(device_id, NetworkTrafficLifecycle::Intercepting, traffic_id, application_id, opened);
        state.mechanism = Some(REACT_NATIVE_MECHANISM.to_owned());
        state.requires_relaunch = Some(false);
        state.verified = Some(true);
        state.source = Some(NetworkTrafficSource::Javascript);
        state.inspector = Some(inspector_of(&source.status()));
        self.publish(
            device_id,
            ActiveTraffic { state: state.clone(), opened: opened.clone(), source: TrafficSource::ReactNative(source) },
        )?;
        Ok(Some(state))
    }

    /// Makes the traffic active, unless the start was stopped meanwhile.
    fn publish(&self, device_id: &DeviceId, traffic: ActiveTraffic) -> TrailResult<()> {
        self.change(device_id, |state| {
            check_open(state, device_id)?;
            state.entries.insert(device_id.clone(), Entry::Active(traffic));
            Ok(())
        })
    }

    fn require_open(&self, device_id: &DeviceId) -> TrailResult<()> {
        check_open(&lock(&self.state), device_id)
    }

    async fn roll_back(&self, device_id: &DeviceId, traffic_id: &str, attempt: Attempt) {
        if attempt.guest_configured
            && let Some(opened) = &attempt.opened
            && let Err(error) = self.configuration.runtime.clear_network_proxy_using(opened.handle.access()).await
        {
            LOG.debug(
                "Network guest rollback failed after traffic start failure",
                &[
                    ("traffic", LogValue::id(traffic_id)),
                    ("device", LogValue::public(device_id.clone())),
                    ("error", LogValue::error(&error)),
                ],
            );
        }
        if let Some(source) = attempt.inspection {
            source.stop().await;
        }
        if let Some(proxy) = attempt.proxy {
            proxy.stop().await;
        }
        if let Some(source) = attempt.react_native {
            source.stop().await;
        }
        if attempt.broker_activated {
            self.configuration.broker.close_traffic(device_id, traffic_id, NetworkEventStreamCloseReason::Invalidated);
        }
        if let Some(opened) = attempt.opened {
            opened.handle.close();
        }
        self.remove(device_id);
    }

    pub async fn state(&self, device_id: &DeviceId) -> TrailResult<NetworkTrafficState> {
        let entry = lock(&self.state).entries.get(device_id).cloned();
        match entry {
            None => Ok(NetworkTrafficState::new(device_id.clone(), NetworkTrafficLifecycle::Off)),
            Some(Entry::Transition(state)) => Ok(state),
            Some(Entry::Active(traffic)) => self.refresh(&traffic).await,
        }
    }

    pub async fn read_body(&self, traffic_id: &str, reference: NetworkBodyReference) -> TrailResult<Vec<u8>> {
        self.artifact(traffic_id, move |store| store.read_body(&reference)).await
    }

    pub async fn export_har(&self, traffic_id: &str) -> TrailResult<Vec<u8>> {
        self.artifact(traffic_id, |store| store.export_har()).await
    }

    pub async fn backfill(&self, traffic_id: &str, limit: i64) -> TrailResult<Vec<NetworkEvent>> {
        self.artifact(traffic_id, move |store| store.backfill(limit)).await
    }

    async fn artifact<T: Send + 'static>(
        &self,
        traffic_id: &str,
        read: impl FnOnce(&NetworkTrafficArtifactStore) -> Result<T, NetworkTrafficArtifactError> + Send + 'static,
    ) -> TrailResult<T> {
        let (artifacts, traffic_id) = (self.artifacts.clone(), traffic_id.to_owned());
        off_thread(move || artifacts.existing_traffic(&traffic_id).and_then(|store| read(&store)))
            .await?
            .map_err(artifact_error)
    }

    pub async fn apply_condition(
        &self,
        traffic_id: &str,
        condition: NetworkCondition,
    ) -> TrailResult<NetworkConditionState> {
        self.condition(traffic_id, ConditionAction::Apply(condition)).await
    }

    pub async fn clear_condition(&self, traffic_id: &str) -> TrailResult<NetworkConditionState> {
        self.condition(traffic_id, ConditionAction::Clear).await
    }

    pub async fn condition_state(&self, traffic_id: &str) -> TrailResult<NetworkConditionState> {
        self.condition(traffic_id, ConditionAction::Read).await
    }

    pub async fn reconcile_condition(&self, traffic_id: &str) -> TrailResult<NetworkConditionState> {
        self.condition(traffic_id, ConditionAction::Reconcile).await
    }

    async fn condition(&self, traffic_id: &str, action: ConditionAction) -> TrailResult<NetworkConditionState> {
        // Release the map before touching the engine. A detached write can finish
        // during stop, so the app source serializes writes with its final restore.
        let source = self.condition_source(traffic_id)?;
        let runtime = match source {
            TrafficSource::Instance(source) => return source.condition(traffic_id, action).await,
            TrafficSource::Proxy(proxy) => match action {
                ConditionAction::Apply(condition) => proxy.apply_network_condition(condition)?,
                ConditionAction::Clear => proxy.clear_network_condition()?,
                ConditionAction::Read => proxy.current_network_condition()?,
                ConditionAction::Reconcile => proxy.reconcile_network_condition()?,
            },
            TrafficSource::Jdwp(_) => {
                return Err(TrailError::new(
                    TrailErrorCode::CapabilityUnavailable,
                    "Network conditions require a proxy. The Android debugger only observes requests.",
                )
                .detail("source", NetworkTrafficSource::Debug.as_str()));
            }
            TrafficSource::Debug(_) => {
                return Err(TrailError::new(
                    TrailErrorCode::CapabilityUnavailable,
                    "Network conditions are unavailable for read-only HTTP diagnostics.",
                )
                .detail("source", NetworkTrafficSource::Debug.as_str()));
            }
            TrafficSource::ReactNative(_) => {
                return Err(TrailError::new(
                    TrailErrorCode::CapabilityUnavailable,
                    "Network conditions need the proxy; this traffic reads the app's JavaScript through Metro.",
                )
                .detail("trafficId", traffic_id)
                .detail("source", NetworkTrafficSource::Javascript.as_str()));
            }
        };
        public_condition(runtime, traffic_id)
    }

    fn condition_source(&self, traffic_id: &str) -> TrailResult<TrafficSource> {
        let state = lock(&self.state);
        let entry = state.entries.values().find(|entry| entry.state().traffic_id.as_deref() == Some(traffic_id));
        match entry {
            Some(Entry::Active(active)) => Ok(active.source.clone()),
            Some(Entry::Transition(_)) => Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Network condition is unavailable while the traffic is transitioning.",
            )
            .retryable(true)
            .detail("trafficId", traffic_id)),
            None => Err(TrailError::new(TrailErrorCode::TargetNotFound, "Network traffic was not found.")
                .detail("reason", "not_listed")
                .detail("trafficId", traffic_id)),
        }
    }

    /// Runs to its end even when the request that asked for it goes away.
    pub async fn stop(self: &Arc<Self>, device_id: &DeviceId) -> TrailResult<NetworkTrafficState> {
        let (controller, device_id) = (self.clone(), device_id.clone());
        detached(async move { controller.stop_traffic(&device_id).await }).await
    }

    async fn stop_traffic(&self, device_id: &DeviceId) -> NetworkTrafficState {
        self.stop_matching(device_id, None).await
    }

    async fn stop_matching(
        &self,
        device_id: &DeviceId,
        expected: Option<std::sync::Weak<AppTraffic>>,
    ) -> NetworkTrafficState {
        let off = NetworkTrafficState::new(device_id.clone(), NetworkTrafficLifecycle::Off);
        enum Stop {
            Nothing,
            Await,
            CleanUp(Box<ActiveTraffic>),
        }
        let stop = self.change(device_id, |state| match state.entries.get(device_id).cloned() {
            entry if expected.as_ref().is_some_and(|expected| !matches!(entry.as_ref(),
                Some(Entry::Active(ActiveTraffic {source:TrafficSource::Instance(source),..})) if expected.ptr_eq(&Arc::downgrade(source))
            )) => Stop::Nothing,
            None => Stop::Nothing,
            Some(Entry::Transition(mut stopping)) => {
                state.termination_requests.insert(device_id.clone());
                stopping.lifecycle = NetworkTrafficLifecycle::Stopping;
                stopping.reason = Some("network-traffic-stop-requested".to_owned());
                state.entries.insert(device_id.clone(), Entry::Transition(stopping));
                Stop::Await
            }
            Some(Entry::Active(traffic)) => {
                let mut stopping = traffic.state.clone();
                stopping.lifecycle = NetworkTrafficLifecycle::Stopping;
                state.entries.insert(device_id.clone(), Entry::Transition(stopping));
                Stop::CleanUp(Box::new(traffic))
            }
        });
        match stop {
            Stop::Nothing => off,
            Stop::Await => {
                self.wait_until(|state| !matches!(state.entries.get(device_id), Some(Entry::Transition(_)))).await;
                off
            }
            Stop::CleanUp(traffic) => {
                let reason = self.clean_up(*traffic, NetworkEventStreamCloseReason::TrafficStopped).await;
                self.remove(device_id);
                NetworkTrafficState { reason, ..off }
            }
        }
    }

    /// Stops every traffic and admits none any more.
    pub async fn shutdown(&self) {
        let first = !std::mem::replace(&mut lock(&self.state).closing, true);
        self.wait_until(|state| !state.entries.values().any(|entry| matches!(entry, Entry::Transition(_)))).await;
        if !first {
            return;
        }
        let entries = std::mem::take(&mut lock(&self.state).entries);
        for (device_id, entry) in entries {
            self.signal.notify(&device_id);
            if let Entry::Active(traffic) = entry {
                self.clean_up(traffic, NetworkEventStreamCloseReason::DaemonShutdown).await;
            }
        }
    }

    async fn refresh(&self, traffic: &ActiveTraffic) -> TrailResult<NetworkTrafficState> {
        let mut refreshed = traffic.state.clone();
        refreshed.open_connection_count = 0;
        match &traffic.source {
            TrafficSource::Jdwp(source) => {
                refreshed.verified = Some(source.observed.load(std::sync::atomic::Ordering::Acquire));
                if source.cancel.is_cancelled() {
                    refreshed.lifecycle = NetworkTrafficLifecycle::Failed;
                    refreshed.verified = Some(false);
                    refreshed.reason = Some("android-debugger-disconnected".to_owned());
                }
            }
            TrafficSource::Instance(_) => {}
            TrafficSource::Proxy(proxy) => {
                let host = proxy.probe();
                let request = NetworkProxyProbeRequest::new(
                    refreshed.traffic_id.clone().unwrap_or_default(),
                    refreshed.application_id.clone().unwrap_or_default(),
                )?;
                let guest = self
                    .configuration
                    .runtime
                    .probe_network_proxy_using(traffic.opened.handle.access(), &request)
                    .await?;
                let verified = host.running && guest.verified;
                refreshed.lifecycle = if verified {
                    NetworkTrafficLifecycle::Intercepting
                } else {
                    NetworkTrafficLifecycle::ReattachRequired
                };
                refreshed.reason = if host.running {
                    guest.reason.or_else(|| (!verified).then(|| "network-attachment-unverified".to_owned()))
                } else {
                    Some("network-proxy-not-running".to_owned())
                };
                // Settled once the attachment is verified after the relaunch: a flag left on kept
                // clients showing "relaunch" over a traffic that was already intercepting.
                if verified {
                    refreshed.requires_relaunch = Some(false);
                }
                refreshed.verified = Some(verified);
                refreshed.open_connection_count = i64::try_from(host.open_connection_count).unwrap_or(i64::MAX);
            }
            TrafficSource::Debug(source) => {
                let status = *source.status.borrow();
                refreshed.verified = Some(status == InspectionStatus::Verified);
                if let InspectionStatus::Ended(clean) = status {
                    refreshed.lifecycle = NetworkTrafficLifecycle::Failed;
                    refreshed.reason = Some(if clean { "ios_http_disconnected" } else { CLEANUP_PENDING }.into());
                }
            }
            // A JavaScript traffic stays `intercepting` while it reconnects after an app relaunch
            // or a Metro restart; `verified` false and the reason say it is detached.
            TrafficSource::ReactNative(source) => {
                let status = source.status();
                refreshed.lifecycle = NetworkTrafficLifecycle::Intercepting;
                refreshed.proxy = None;
                refreshed.ca_installed = None;
                refreshed.requires_relaunch = Some(false);
                refreshed.verified = Some(status.connected);
                refreshed.reason = (!status.connected).then(|| "react-native-inspector-reconnecting".to_owned());
                refreshed.inspector = Some(inspector_of(&status));
            }
        }
        self.store(&refreshed);
        Ok(refreshed)
    }

    /// Keeps a refreshed state, unless the traffic it was read from is gone.
    fn store(&self, refreshed: &NetworkTrafficState) {
        let device_id = &refreshed.device_id;
        self.change(device_id, |state| {
            if !state.closing
                && let Some(Entry::Active(current)) = state.entries.get_mut(device_id)
                && current.state.traffic_id == refreshed.traffic_id
            {
                current.state = refreshed.clone();
            }
        });
    }

    async fn clean_up(&self, traffic: ActiveTraffic, terminal: NetworkEventStreamCloseReason) -> Option<String> {
        let mut reason = None;
        match &traffic.source {
            TrafficSource::Jdwp(source) => {
                source.cancel.cancel();
                if let Some(task) = source.task.lock().await.take()
                    && task.await.is_err()
                {
                    LOG.debug("Android traffic drain failed", &[]);
                    reason = Some("network-debug-cleanup-failed".to_owned());
                }
            }
            TrafficSource::Instance(source) => {
                if let Err(error) = source.stop().await {
                    reason = Some("app-connectivity-cleanup-failed".to_owned());
                    LOG.debug(
                        "Unable to clear the app connectivity override",
                        &[("error.code", LogValue::public(error.code))],
                    );
                }
            }
            TrafficSource::ReactNative(source) => source.stop().await,
            TrafficSource::Debug(source) => {
                if !source.stop().await {
                    reason = Some(CLEANUP_PENDING.into());
                }
            }
            TrafficSource::Proxy(proxy) => {
                let access = traffic.opened.handle.access();
                if let Err(error) = self.configuration.runtime.clear_network_proxy_using(access).await {
                    reason = Some("network-guest-cleanup-failed".to_owned());
                    LOG.debug(
                        "Network guest cleanup failed",
                        &[
                            ("traffic", LogValue::private(traffic.state.traffic_id.as_deref().unwrap_or("unknown"))),
                            ("device", LogValue::public(traffic.state.device_id.clone())),
                            ("error", LogValue::error(&error)),
                        ],
                    );
                }
                proxy.stop().await;
            }
        }
        if let Some(traffic_id) = &traffic.state.traffic_id {
            self.configuration.broker.close_traffic(&traffic.state.device_id, traffic_id, terminal);
        }
        traffic.opened.handle.close();
        reason
    }

    /// The root certificate where the device's tools read it from.
    async fn persist_certificate(&self, pem: &str) -> TrailResult<PathBuf> {
        let directory = certificate_directory(&self.configuration.data_directory);
        let pem = pem.to_owned();
        off_thread(move || {
            std::fs::create_dir_all(&directory).map_err(|error| internal(error.to_string()))?;
            let path = directory.join("root-cert.pem");
            DaemonSecureFile::write_atomically(pem.as_bytes(), &path).map_err(|error| internal(error.to_string()))?;
            Ok(path)
        })
        .await?
    }
}

fn check_open(state: &State, device_id: &DeviceId) -> TrailResult<()> {
    if state.closing {
        return Err(unavailable());
    }
    if state.termination_requests.contains(device_id) {
        return Err(TrailError::new(
            TrailErrorCode::Cancelled,
            "Network traffic start was stopped before attachment completed.",
        ));
    }
    Ok(())
}

fn opened_state(
    device_id: &DeviceId,
    lifecycle: NetworkTrafficLifecycle,
    traffic_id: &str,
    application_id: &str,
    opened: &OpenedSession,
) -> NetworkTrafficState {
    let mut state = NetworkTrafficState::new(device_id.clone(), lifecycle);
    state.traffic_id = Some(traffic_id.to_owned());
    state.application_id = Some(application_id.to_owned());
    state.session_id = Some(opened.snapshot.session_id.clone());
    state.generation = Some(opened.snapshot.generation);
    state
}

fn inspector_of(status: &ReactNativeTrafficStatus) -> NetworkTrafficInspector {
    NetworkTrafficInspector::new(
        status.endpoint.to_string(),
        status.target_id.clone(),
        status.react_native_version.clone(),
    )
}

fn public_condition(state: NetworkConditionRuntimeState, traffic_id: &str) -> TrailResult<NetworkConditionState> {
    NetworkConditionState::new(traffic_id, state.condition, state.generation)
}

fn unavailable() -> TrailError {
    TrailError::new(TrailErrorCode::DaemonUnavailable, "The daemon is stopping Network traffic admission.")
        .retryable(true)
}

fn internal(message: String) -> TrailError {
    TrailError::new(TrailErrorCode::Internal, message)
}

fn artifact_error(error: NetworkTrafficArtifactError) -> TrailError {
    match error {
        NetworkTrafficArtifactError::Trail(error) => error,
        other => {
            LOG.debug("Network traffic artifacts could not be read", &[("error", LogValue::error(&other))]);
            internal("The Network traffic artifacts could not be read.".to_owned())
        }
    }
}

/// File work off the runtime's threads.
async fn off_thread<T: Send + 'static>(work: impl FnOnce() -> T + Send + 'static) -> TrailResult<T> {
    match tokio::task::spawn_blocking(work).await {
        Ok(value) => Ok(value),
        Err(error) if error.is_panic() => std::panic::resume_unwind(error.into_panic()),
        Err(_) => Err(unavailable()),
    }
}

async fn detached<T: Send + 'static>(work: impl Future<Output = T> + Send + 'static) -> TrailResult<T> {
    match tokio::spawn(work).await {
        Ok(value) => Ok(value),
        Err(error) if error.is_panic() => std::panic::resume_unwind(error.into_panic()),
        Err(_) => Err(unavailable()),
    }
}

/// The daemon's network traffic as a part of its life cycle.
impl NetworkTraffic {
    /// Once a write starts, its readback and notification belong to the
    /// traffic even if the requesting client goes away.
    pub(crate) async fn change_condition(
        self: &Arc<Self>,
        traffic_id: &str,
        action: ConditionAction,
    ) -> TrailResult<NetworkConditionState> {
        let traffic = self.clone();
        let id = traffic_id.to_owned();
        detached(async move {
            let result = traffic.controller.condition(&id, action).await;
            traffic.condition_signal.notify(&id);
            result
        })
        .await?
    }
}

pub(crate) struct NetworkTraffic {
    pub(crate) controller: Arc<DaemonNetworkTrafficController>,
    /// A condition of this traffic was changed, or may have been.
    pub(crate) condition_signal: ChangeSignal<String>,
}

#[async_trait]
impl DaemonFeature for NetworkTraffic {
    fn blocks_retirement(&self) -> bool {
        self.controller.blocks_retirement()
    }

    /// The traffic of a device that is going away is stopped once its other owners let go.
    async fn settle_device(&self, transition: &DeviceTransition) -> TrailResult<()> {
        self.controller.stop(&transition.device_id).await?;
        Ok(())
    }

    fn shutdown_stage(&self) -> ShutdownStage {
        ShutdownStage::NetworkTraffic
    }

    async fn shutdown(&self) {
        self.controller.shutdown().await;
    }
}

const CLEANUP_PENDING: &str = "ios_http_cleanup_pending";

fn cleanup_pending() -> TrailError {
    TrailError::new(
        TrailErrorCode::CapabilityUnavailable,
        "Reconnect the device to confirm HTTP recording has stopped.",
    )
    .detail("reason", CLEANUP_PENDING)
    .retryable(true)
}

fn javascript_unavailable() -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "JavaScript inspection is unavailable.")
        .detail("reason", "javascript_unavailable")
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum InspectionStatus {
    Waiting,
    Verified,
    Ended(bool),
}

struct Inspection {
    stop: watch::Sender<bool>,
    status: watch::Receiver<InspectionStatus>,
}

impl Inspection {
    #[allow(clippy::too_many_arguments)]
    fn run(
        reader: Arc<dyn DebugTraffic>,
        mut receipt: watch::Receiver<bool>,
        pump: NetworkProxyEventPump,
        mut generations: EventStream<SessionGenerationEvent>,
        opened: Arc<OpenedSession>,
        signal: ChangeSignal<DeviceId>,
        broker: Arc<NetworkEventBroker>,
        device: DeviceId,
        traffic: String,
    ) -> Arc<Self> {
        let (stop, mut stopping) = watch::channel(false);
        let (status, observed) = watch::channel(InspectionStatus::Waiting);
        // The task owns the stop even if a caller cancels its request. Dropping the last
        // sender also wakes it. Never carry a reader over to a replacement generation.
        tokio::spawn(async move {
            // No observation can enter the journal until the caller receives its start.
            // A failed publication rolls back while the caller is still waiting.
            let accepted = tokio::select! {
                biased;
                _ = stopping.changed() => false,
                _ = receipt.changed() => *receipt.borrow(),
            };
            let requested = loop {
                if !accepted {
                    break *stopping.borrow();
                }
                tokio::select! {
                    biased;
                    _ = stopping.changed() => break true,
                    generation = generations.next() => match generation {
                        Some(SessionGenerationEvent::Ready(access))
                            if access.session_id() == opened.snapshot.session_id && access.generation() == opened.snapshot.generation => {}
                        _ => break false,
                    },
                    result = reader.next() => {
                        let Ok(observations) = result else {
                            LOG.debug("HTTP observation stream ended", &[]);
                            break false;
                        };
                        if observations.is_empty() { break false; }
                        for observation in observations { pump.offer(observation); }
                        if *status.borrow() == InspectionStatus::Waiting {
                            status.send_replace(InspectionStatus::Verified);
                            signal.notify(&device);
                        }
                    }
                }
            };
            let clean = reader.stop().await.is_ok();
            if !clean {
                LOG.debug("HTTP recording stop unconfirmed", &[]);
            }
            pump.finish().await;
            if !requested {
                opened.handle.close();
            }
            status.send_replace(InspectionStatus::Ended(clean));
            if !requested {
                broker.close_traffic(&device, &traffic, NetworkEventStreamCloseReason::Invalidated);
                signal.notify(&device);
            }
            // The device turns recording off when it is back. Until then, or until nobody holds this inspection, the
            // stop is pending.
            if !clean {
                tokio::select! {
                    () = status.closed() => {}
                    () = reader.turned_off() => {
                        status.send_replace(InspectionStatus::Ended(true));
                        signal.notify(&device);
                    }
                }
            }
        });
        Arc::new(Self { stop, status: observed })
    }

    fn failed(&self) -> bool {
        matches!(*self.status.borrow(), InspectionStatus::Ended(_))
    }

    async fn stop(&self) -> bool {
        self.stop.send_replace(true);
        let mut status = self.status.clone();
        loop {
            if let InspectionStatus::Ended(clean) = *status.borrow_and_update() {
                return clean;
            }
            if status.changed().await.is_err() {
                LOG.debug("HTTP recording task ended without a stop receipt", &[]);
                return false;
            }
        }
    }
}
