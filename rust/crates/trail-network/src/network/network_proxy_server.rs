//! The host side of the intercepting HTTP and HTTPS proxy: its listener, its connections and the
//! condition they are shaped to.

use std::fmt;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use rustls::ClientConfig;
use rustls_platform_verifier::BuilderVerifierExt;
use tokio::net::TcpListener;
use tokio::sync::oneshot;
use tokio::task::JoinSet;
use trail_base::{ContinuousRuntimeClock, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};

use crate::network::network_conditioner::{
    NetworkConditionCoordinator, NetworkConditionRuntimeState, NetworkConditionWaitScheduler,
};
use crate::network::network_direct_dns::{DEFAULT_TIMEOUT, Nameserver, system_nameservers};
use crate::network::network_proxy_certificate_authority::NetworkProxyCertificateAuthority;
use crate::network::network_proxy_event_pump::{
    NetworkProxyDroppedEventSink, NetworkProxyEventPump, NetworkProxyEventSink,
};
use crate::network::network_proxy_pipeline::{ProxyContext, serve_connection};
use crate::network::network_traffic_artifact_store::NetworkTrafficArtifactStore;
use crate::tools::network_condition_models::NetworkCondition;

static LOG: Logger = Logger::new(Area::Daemon, "network-proxy");

/// The only address the proxy listens on.
const LOOPBACK: &str = "127.0.0.1";
const ACCEPT_RETRY_DELAY: Duration = Duration::from_millis(100);

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every critical section here leaves the state whole even if it panics.
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NetworkProxyServerEndpoint {
    pub host: String,
    pub port: u16,
    pub certificate_authority_pem: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NetworkProxyServerProbe {
    pub running: bool,
    pub host: Option<String>,
    pub port: Option<u16>,
    pub open_connection_count: usize,
}

#[derive(Debug)]
pub enum NetworkProxyServerError {
    InvalidBindAddress,
    MissingBoundPort,
    UpstreamTls(rustls::Error),
    Listen(std::io::Error),
}

impl fmt::Display for NetworkProxyServerError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidBindAddress => f.write_str("The network proxy listens on 127.0.0.1 only."),
            Self::MissingBoundPort => f.write_str("The network proxy has no bound port."),
            Self::UpstreamTls(error) => write!(f, "The network proxy could not prepare TLS: {error}"),
            Self::Listen(error) => write!(f, "The network proxy could not listen: {error}"),
        }
    }
}

impl std::error::Error for NetworkProxyServerError {}

/// Everything one proxy is built from. `new` gives the production values.
pub struct NetworkProxyServerConfiguration {
    pub host: String,
    pub port: u16,
    pub certificate_authority: Arc<NetworkProxyCertificateAuthority>,
    /// What an upstream server is verified with; `None` is the operating system's verdict.
    pub upstream_tls: Option<Arc<ClientConfig>>,
    pub artifact_store: Option<Arc<NetworkTrafficArtifactStore>>,
    pub conditioner: Arc<NetworkConditionCoordinator>,
    pub wait_scheduler: NetworkConditionWaitScheduler,
    pub direct_dns_nameservers: Arc<dyn Fn() -> Vec<Nameserver> + Send + Sync>,
    pub direct_dns_timeout: Duration,
    pub event_sink: NetworkProxyEventSink,
    pub dropped_event_sink: NetworkProxyDroppedEventSink,
    pub clock: SharedClock,
}

impl NetworkProxyServerConfiguration {
    pub fn new(
        certificate_authority: Arc<NetworkProxyCertificateAuthority>,
        event_sink: NetworkProxyEventSink,
    ) -> Self {
        let clock = ContinuousRuntimeClock::shared();
        Self {
            host: LOOPBACK.to_owned(),
            port: 0,
            certificate_authority,
            upstream_tls: None,
            artifact_store: None,
            conditioner: Arc::new(NetworkConditionCoordinator::new(clock.clone())),
            wait_scheduler: NetworkConditionWaitScheduler::clock(clock.clone()),
            direct_dns_nameservers: Arc::new(system_nameservers),
            direct_dns_timeout: DEFAULT_TIMEOUT,
            event_sink,
            dropped_event_sink: Arc::new(|_| Box::pin(async {})),
            clock,
        }
    }
}

struct Running {
    endpoint: NetworkProxyServerEndpoint,
    _own: trail_host::OwnPort,
    stop: oneshot::Sender<()>,
    listener: tokio::task::JoinHandle<()>,
    event_pump: Arc<NetworkProxyEventPump>,
}

/// Owns the host side of the traffic proxy. Each connection is its own task; the whole life cycle
/// is serialized here.
pub struct NetworkProxyServer {
    configuration: NetworkProxyServerConfiguration,
    upstream_tls: Arc<ClientConfig>,
    open_connections: Arc<AtomicUsize>,
    /// One start or stop at a time.
    lifecycle: tokio::sync::Mutex<()>,
    running: Mutex<Option<Running>>,
}

struct OpenConnection(Arc<AtomicUsize>);

impl OpenConnection {
    fn new(count: Arc<AtomicUsize>) -> Self {
        count.fetch_add(1, Ordering::SeqCst);
        Self(count)
    }
}

impl Drop for OpenConnection {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::SeqCst);
    }
}

fn platform_verified_tls() -> Result<ClientConfig, rustls::Error> {
    let provider = Arc::new(trail_remote::crypto_provider());
    Ok(ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()?
        .with_platform_verifier()?
        .with_no_client_auth())
}

impl NetworkProxyServer {
    pub fn new(configuration: NetworkProxyServerConfiguration) -> Result<Self, NetworkProxyServerError> {
        if configuration.host != LOOPBACK {
            return Err(NetworkProxyServerError::InvalidBindAddress);
        }
        let upstream_tls = match &configuration.upstream_tls {
            Some(config) => config.clone(),
            None => Arc::new(platform_verified_tls().map_err(NetworkProxyServerError::UpstreamTls)?),
        };
        Ok(Self {
            configuration,
            upstream_tls,
            open_connections: Arc::default(),
            lifecycle: tokio::sync::Mutex::new(()),
            running: Mutex::default(),
        })
    }

    pub async fn start(&self) -> Result<NetworkProxyServerEndpoint, NetworkProxyServerError> {
        let _lifecycle = self.lifecycle.lock().await;
        if let Some(endpoint) = self.listening_endpoint() {
            return Ok(endpoint);
        }
        // A prior listener may have ended without an explicit stop: tear it down before
        // replacing it, so start stays idempotent.
        self.tear_down().await;

        let listener =
            TcpListener::bind((LOOPBACK, self.configuration.port)).await.map_err(NetworkProxyServerError::Listen)?;
        let port = listener.local_addr().map_err(|_| NetworkProxyServerError::MissingBoundPort)?.port();
        let endpoint = NetworkProxyServerEndpoint {
            host: LOOPBACK.to_owned(),
            port,
            certificate_authority_pem: self.configuration.certificate_authority.root_certificate_pem(),
        };
        let event_pump = Arc::new(NetworkProxyEventPump::new(
            NetworkProxyEventPump::DEFAULT_MAXIMUM_EVENTS,
            NetworkProxyEventPump::DEFAULT_MAXIMUM_BYTES,
            self.configuration.artifact_store.clone(),
            self.configuration.event_sink.clone(),
            self.configuration.dropped_event_sink.clone(),
        ));
        let context = Arc::new(ProxyContext {
            certificate_authority: self.configuration.certificate_authority.clone(),
            upstream_tls: self.upstream_tls.clone(),
            conditioner: self.configuration.conditioner.clone(),
            wait_scheduler: self.configuration.wait_scheduler.clone(),
            direct_dns_nameservers: self.configuration.direct_dns_nameservers.clone(),
            direct_dns_timeout: self.configuration.direct_dns_timeout,
            event_offer: event_pump.offer_function(),
            clock: self.configuration.clock.clone(),
        });
        let (stop, stopped) = oneshot::channel();
        let listener = tokio::spawn(accept(listener, context, self.open_connections.clone(), stopped));
        *lock(&self.running) = Some(Running {
            endpoint: endpoint.clone(),
            _own: trail_host::OwnPort::hold(port),
            stop,
            listener,
            event_pump,
        });
        Ok(endpoint)
    }

    fn listening_endpoint(&self) -> Option<NetworkProxyServerEndpoint> {
        lock(&self.running)
            .as_ref()
            .filter(|running| !running.listener.is_finished())
            .map(|running| running.endpoint.clone())
    }

    pub fn probe(&self) -> NetworkProxyServerProbe {
        let endpoint = self.listening_endpoint();
        NetworkProxyServerProbe {
            running: endpoint.is_some(),
            host: endpoint.as_ref().map(|endpoint| endpoint.host.clone()),
            port: endpoint.map(|endpoint| endpoint.port),
            open_connection_count: self.open_connections.load(Ordering::SeqCst),
        }
    }

    pub fn apply_network_condition(&self, condition: NetworkCondition) -> TrailResult<NetworkConditionRuntimeState> {
        self.require_running_conditioner()?;
        self.configuration.conditioner.apply(condition)
    }

    pub fn clear_network_condition(&self) -> TrailResult<NetworkConditionRuntimeState> {
        self.require_running_conditioner()?;
        self.configuration.conditioner.clear()
    }

    pub fn current_network_condition(&self) -> TrailResult<NetworkConditionRuntimeState> {
        self.require_running_conditioner()?;
        Ok(self.configuration.conditioner.current())
    }

    pub fn reconcile_network_condition(&self) -> TrailResult<NetworkConditionRuntimeState> {
        self.current_network_condition()
    }

    /// Closes the listener and every connection, then delivers the events already accepted.
    pub async fn stop(&self) {
        let _lifecycle = self.lifecycle.lock().await;
        self.tear_down().await;
    }

    async fn tear_down(&self) {
        let Some(running) = lock(&self.running).take() else { return };
        if running.stop.send(()).is_err() {
            LOG.debug("Network proxy listener had already ended", &[]);
        }
        if let Err(error) = running.listener.await {
            LOG.debug("Network proxy listener close failed", &[("error", LogValue::error(&error))]);
        }
        running.event_pump.finish().await;
    }

    fn require_running_conditioner(&self) -> TrailResult<()> {
        if self.listening_endpoint().is_some() {
            return Ok(());
        }
        Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "Network condition requires a running traffic proxy.",
        )
        .retryable(true))
    }
}

/// Accepts until stopped, then closes every connection still open.
async fn accept(
    listener: TcpListener,
    context: Arc<ProxyContext>,
    open_connections: Arc<AtomicUsize>,
    mut stopped: oneshot::Receiver<()>,
) {
    let mut connections = JoinSet::new();
    loop {
        tokio::select! {
            // A dropped server is a stopped one.
            _ = &mut stopped => break,
            accepted = listener.accept() => match accepted {
                Ok((stream, _)) => {
                    let counted = OpenConnection::new(open_connections.clone());
                    let context = context.clone();
                    connections.spawn(async move {
                        let _counted = counted;
                        serve_connection(context, stream).await;
                    });
                }
                Err(error) => {
                    LOG.debug("Network proxy could not accept a connection", &[("error", LogValue::error(&error))]);
                    context.clock.sleep_for(ACCEPT_RETRY_DELAY).await;
                }
            },
            Some(ended) = connections.join_next() => {
                if let Err(error) = ended {
                    LOG.debug("Network proxy connection task failed", &[("error", LogValue::error(&error))]);
                }
            }
        }
    }
    drop(listener);
    connections.shutdown().await;
}
