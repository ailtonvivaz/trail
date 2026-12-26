//! Network traffic read from a React Native app's JavaScript over its inspector (CDP via Metro).
//!
//! Owned by the device's traffic entry from start to stop. Observations go through the same pump
//! as the proxy's, so storage, flows, bodies, HAR and the live stream are shared. When the
//! debugger socket ends (app killed, Metro restarted) it relocates the same app instance and
//! reconnects until stopped; a JS reload keeps the socket (`nativePageReloads`).

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use futures_util::future::BoxFuture;
use serde_json::{Value, json};
use trail_base::{EventStream, OwnedTask, SharedClock};
use trail_logging::{Area, LogValue, Logger};
use trail_react_native::{
    CDP_EVENT_BUFFER, CdpError, CdpEvent, CdpSession, MetroEndpoint, MetroTarget, ReactNativeInspectorError,
};

use crate::network::network_body_capture::NetworkProxyObservation;
use crate::network::network_proxy_event_pump::{
    NetworkProxyDroppedEventSink, NetworkProxyEventPump, NetworkProxyEventSink,
};
use crate::network::network_traffic_artifact_store::NetworkTrafficArtifactStore;
use crate::network::react_native::react_native_network_mapper::{CdpResponseBody, ReactNativeNetworkMapper};

static LOG: Logger = Logger::new(Area::Daemon, "network-traffic");

pub type ReactNativeTrafficConnect = Arc<
    dyn Fn(MetroTarget, MetroEndpoint) -> BoxFuture<'static, Result<Arc<dyn CdpSession>, ReactNativeInspectorError>>
        + Send
        + Sync,
>;
/// Finds the same app instance again; `None` while it cannot be reached.
pub type ReactNativeTrafficRelocate =
    Arc<dyn Fn() -> BoxFuture<'static, Option<(MetroTarget, MetroEndpoint)>> + Send + Sync>;
pub type ReactNativeStatusChange = Arc<dyn Fn() + Send + Sync>;

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every critical section here leaves the state whole even if it panics.
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReactNativeTrafficStatus {
    pub connected: bool,
    pub endpoint: MetroEndpoint,
    pub target_id: String,
    pub react_native_version: Option<String>,
}

/// What a source is built from.
pub struct ReactNativeTrafficSourceConfiguration {
    pub target: MetroTarget,
    pub endpoint: MetroEndpoint,
    pub artifact_store: Option<Arc<NetworkTrafficArtifactStore>>,
    pub event_sink: NetworkProxyEventSink,
    pub dropped_sink: NetworkProxyDroppedEventSink,
    pub connect: ReactNativeTrafficConnect,
    pub relocate: ReactNativeTrafficRelocate,
    pub reconnect_delays: Vec<Duration>,
    pub clock: SharedClock,
}

impl ReactNativeTrafficSourceConfiguration {
    pub fn default_reconnect_delays() -> Vec<Duration> {
        [250, 500, 1_000, 2_000].into_iter().map(Duration::from_millis).collect()
    }
}

struct Attachment {
    connection: Arc<dyn CdpSession>,
    /// Subscribed before `Network.enable`, so no event between the answer and the read is lost.
    events: EventStream<CdpEvent>,
    generation: u64,
}

struct SourceState {
    target: MetroTarget,
    endpoint: MetroEndpoint,
    connection: Option<Arc<dyn CdpSession>>,
    generation: u64,
    react_native_version: Option<String>,
    stopped: bool,
    status_change: Option<ReactNativeStatusChange>,
}

struct Source {
    pump: NetworkProxyEventPump,
    connect: ReactNativeTrafficConnect,
    relocate: ReactNativeTrafficRelocate,
    reconnect_delays: Vec<Duration>,
    clock: SharedClock,
    state: Mutex<SourceState>,
}

pub struct ReactNativeTrafficSource {
    source: Arc<Source>,
    run: Mutex<Option<OwnedTask<()>>>,
}

impl ReactNativeTrafficSource {
    /// Starts the pump on the current Tokio runtime.
    pub fn new(configuration: ReactNativeTrafficSourceConfiguration) -> Self {
        let pump = NetworkProxyEventPump::new(
            NetworkProxyEventPump::DEFAULT_MAXIMUM_EVENTS,
            NetworkProxyEventPump::DEFAULT_MAXIMUM_BYTES,
            configuration.artifact_store,
            configuration.event_sink,
            configuration.dropped_sink,
        );
        let state = SourceState {
            target: configuration.target,
            endpoint: configuration.endpoint,
            connection: None,
            generation: 0,
            react_native_version: None,
            stopped: false,
            status_change: None,
        };
        let source = Source {
            pump,
            connect: configuration.connect,
            relocate: configuration.relocate,
            reconnect_delays: configuration.reconnect_delays,
            clock: configuration.clock,
            state: Mutex::new(state),
        };
        Self { source: Arc::new(source), run: Mutex::default() }
    }

    /// Attaches and enables the Network domain. Fails when the target refuses it (a React Native
    /// without network inspection), so the caller can fall back to the proxy.
    pub async fn start(&self) -> Result<(), ReactNativeInspectorError> {
        let attachment = self.source.attach().await?;
        let source = self.source.clone();
        *lock(&self.run) = Some(OwnedTask::spawn(async move { source.run(attachment).await }));
        Ok(())
    }

    /// `handler` runs whenever what `status` answers may have changed: the socket attached or
    /// ended, or the React Native version arrived. It must not block.
    pub fn observe_status_changes(&self, handler: ReactNativeStatusChange) {
        lock(&self.source.state).status_change = Some(handler);
    }

    pub fn status(&self) -> ReactNativeTrafficStatus {
        let state = lock(&self.source.state);
        ReactNativeTrafficStatus {
            connected: state.connection.is_some(),
            endpoint: state.endpoint.clone(),
            target_id: state.target.id.clone(),
            react_native_version: state.react_native_version.clone(),
        }
    }

    pub async fn stop(&self) {
        lock(&self.source.state).stopped = true;
        let run = lock(&self.run).take();
        drop(run);
        let connection = lock(&self.source.state).connection.take();
        if let Some(connection) = connection {
            connection.close().await;
        }
        self.source.pump.finish().await;
    }
}

impl Source {
    fn status_changed(&self) {
        let handler = lock(&self.state).status_change.clone();
        if let Some(handler) = handler {
            handler();
        }
    }

    async fn attach(&self) -> Result<Attachment, ReactNativeInspectorError> {
        let (target, endpoint) = {
            let state = lock(&self.state);
            (state.target.clone(), state.endpoint.clone())
        };
        let connection = (self.connect)(target.clone(), endpoint.clone()).await?;
        connection.start().await;
        let events = connection.subscribe(CDP_EVENT_BUFFER).await;
        // The React Native version is best effort: older targets lack the domain.
        if let Err(error) = connection.call("ReactNativeApplication.enable", json!({})).await {
            LOG.debug("ReactNativeApplication domain unavailable", &[("error", LogValue::error(&error))]);
        }
        if let Err(error) = connection.call("Network.enable", json!({})).await {
            connection.close().await;
            return Err(error.into());
        }
        let generation = {
            let mut state = lock(&self.state);
            state.generation += 1;
            state.connection = Some(connection.clone());
            state.generation
        };
        self.status_changed();
        LOG.debug(
            "React Native network attached",
            &[
                ("target", LogValue::id(&target.id)),
                ("metro", LogValue::private(&endpoint)),
                ("generation", LogValue::public(generation)),
            ],
        );
        Ok(Attachment { connection, events, generation })
    }

    async fn run(&self, attachment: Attachment) {
        let mut attachment = Some(attachment);
        loop {
            if let Some(attached) = attachment.take() {
                self.consume(attached).await;
                lock(&self.state).connection = None;
                self.status_changed();
            }
            if lock(&self.state).stopped {
                return;
            }
            attachment = self.reconnect().await;
            if attachment.is_none() {
                return;
            }
        }
    }

    async fn consume(&self, mut attachment: Attachment) {
        let mut mapper = ReactNativeNetworkMapper::new(attachment.generation, self.clock.clone());
        while let Some(event) = attachment.events.next().await {
            let params = &*event.params;
            let mapped: Result<Vec<NetworkProxyObservation>, _> = match event.method.as_str() {
                "Network.requestWillBeSent" => mapper.request(params).map(|found| found.into_iter().collect()),
                "Network.responseReceived" => mapper.response(params).map(|()| Vec::new()),
                "Network.loadingFinished" => match mapper.finished(params) {
                    Ok(Some((request_id, finished_at))) => {
                        let body = response_body(attachment.connection.as_ref(), &request_id).await;
                        mapper.completion(&request_id, finished_at, body)
                    }
                    Ok(None) => Ok(Vec::new()),
                    Err(error) => Err(error),
                },
                "Network.loadingFailed" => mapper.failed(params).map(|found| found.into_iter().collect()),
                "ReactNativeApplication.metadataUpdated" => {
                    let version = serde_json::from_str::<Value>(params)
                        .ok()
                        .and_then(|value| value.get("reactNativeVersion").and_then(Value::as_str).map(str::to_owned));
                    lock(&self.state).react_native_version = version;
                    self.status_changed();
                    Ok(Vec::new())
                }
                _ => Ok(Vec::new()),
            };
            match mapped {
                Ok(observations) => {
                    for observation in observations {
                        self.pump.offer(observation);
                    }
                }
                Err(error) => LOG.debug(
                    "React Native network event could not be mapped",
                    &[("method", LogValue::private(&event.method)), ("error.type", LogValue::error_type(&error))],
                ),
            }
        }
    }

    /// `None` once stopped.
    async fn reconnect(&self) -> Option<Attachment> {
        let mut attempt = 0;
        loop {
            let delay = self.reconnect_delays.get(attempt).or(self.reconnect_delays.last()).copied();
            attempt += 1;
            self.clock.sleep_for(delay.unwrap_or(Duration::from_secs(2))).await;
            if lock(&self.state).stopped {
                return None;
            }
            let Some((target, endpoint)) = (self.relocate)().await else { continue };
            {
                let mut state = lock(&self.state);
                state.target = target;
                state.endpoint = endpoint;
            }
            match self.attach().await {
                Ok(attachment) => return Some(attachment),
                Err(error) => LOG.debug(
                    "React Native network reattach failed",
                    &[("attempt", LogValue::public(attempt)), ("error", LogValue::error(&error))],
                ),
            }
        }
    }
}

async fn response_body(connection: &dyn CdpSession, request_id: &str) -> Option<CdpResponseBody> {
    let answered = connection.call("Network.getResponseBody", json!({ "requestId": request_id })).await;
    let decoded = answered
        .map_err(|error: CdpError| error.to_string())
        .and_then(|value| serde_json::from_value::<CdpResponseBody>(value).map_err(|error| error.to_string()));
    match decoded {
        Ok(body) => Some(body),
        Err(error) => {
            // Bodies are not kept for every response (aborted or evicted); the flow still closes.
            LOG.debug(
                "React Native response body unavailable",
                &[("request", LogValue::id(request_id)), ("error", LogValue::private(&error))],
            );
            None
        }
    }
}
