//! The remote listener: TLS on the local network (port fixed, default 7411), only while remote
//! access is on. It serves the same operations and streams as the loopback listener, behind the
//! remote policy (`RemoteRequestSecurityPolicy`): paired clients by their certificate.
//!
//! It listens on each local-network address of the computer (`RemoteListenAddresses`), one server per
//! address, never on every interface. On an address from a public range it only admits peers of that
//! address's subnet. It follows the network: an address that appears gets a server, one that goes
//! loses it. With no local network it stays on and waits.

use std::collections::{BTreeMap, BTreeSet};
use std::net::IpAddr;
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, PoisonError, Weak};
use std::time::Duration;

use async_trait::async_trait;
use futures_util::StreamExt as _;
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{mpsc, watch};
use tokio_rustls::TlsAcceptor;
use trail_api::ProtocolVersion;
use trail_base::{OnDrop, OwnedTask, SharedClock, TrailError, TrailErrorCode, TrailResult, run_to_completion};
use trail_daemon_application::DaemonApplication;
use trail_logging::{Area, LogValue, Logger};
use trail_remote::{
    DaemonRemoteIdentity, REMOTE_LISTENER_PORT_IN_USE_REASON, RemoteAccessService, RemoteBonjourAdvertiser,
    RemoteBonjourAnnouncement, RemoteConnectionRegistry, RemoteListenAddress, RemoteListenAddresses,
    RemoteListenerControlling, RemoteNetworkChanges,
};

use super::http_daemon_host_transport::{RemotePeer, RemoteServing, ServerShared, serve_remote_stream, until_stopping};
use super::{
    ContractRouter, DaemonHostTransport, DaemonOperations, DaemonShutdownResponseBarrier, RemoteConnectionLimiter,
    RemoteConnectionLimits,
};
use crate::infrastructure::RemoteRequestSecurityPolicy;
use crate::observations::DaemonObservationChannelContext;
use crate::wire::DaemonRequestGuard;

static LOG: Logger = Logger::new(Area::Daemon, "remote-access");

/// A network change arrives as a burst; the addresses settle a moment later.
const NETWORK_SETTLE_DELAY: Duration = Duration::from_millis(500);

type ListenAddressSource = Arc<dyn Fn() -> Vec<RemoteListenAddress> + Send + Sync>;
type NetworkChangeSource = Arc<dyn Fn() -> RemoteNetworkChanges + Send + Sync>;

/// Evidence outside the public device descriptor, read only for a paired client's list.
pub enum MobileDeviceEvidence {
    Usb([u8; 64]),
    Bonjour(String),
}

pub type MobileDeviceLookup =
    Arc<dyn Fn(String) -> futures_util::future::BoxFuture<'static, Option<MobileDeviceEvidence>> + Send + Sync>;

/// What the listener is made of.
pub struct RemoteHostTransportOptions {
    pub maximum_web_socket_message_bytes: i64,
    pub service_name: String,
    pub limits: RemoteConnectionLimits,
    pub clock: SharedClock,
    pub listen_addresses: ListenAddressSource,
    pub network_changes: NetworkChangeSource,
    /// Whether the listener is announced on the local network (Bonjour).
    pub announces: bool,
    pub mobile_device: Option<MobileDeviceLookup>,
}

impl RemoteHostTransportOptions {
    /// The computer's name, addresses and network, with the listener's own limits.
    pub fn new(clock: SharedClock) -> Self {
        Self {
            maximum_web_socket_message_bytes: DaemonHostTransport::DEFAULT_MAXIMUM_WEB_SOCKET_MESSAGE_BYTES,
            service_name: trail_host::computer_name().unwrap_or_else(|| "Trail Desktop".to_owned()),
            limits: RemoteConnectionLimits::default(),
            clock,
            listen_addresses: Arc::new(RemoteListenAddresses::current),
            network_changes: Arc::new(RemoteListenAddresses::network_changes),
            announces: true,
            mobile_device: None,
        }
    }
}

/// What the listener serves. The service holds the listener and the operations hold the service, so
/// the listener holds them only while it is on.
struct Attached {
    application: Weak<DaemonApplication>,
    operations: Weak<dyn DaemonOperations>,
    service: Weak<RemoteAccessService>,
    observation_channel: DaemonObservationChannelContext,
}

/// What `start` prepared once and every address's server shares.
struct Blueprint {
    identity: DaemonRemoteIdentity,
    port: i64,
    tls: TlsAcceptor,
    application: Arc<DaemonApplication>,
    operations: Arc<dyn DaemonOperations>,
    observation_channel: DaemonObservationChannelContext,
    request_guard: Arc<DaemonRequestGuard>,
    router: Arc<ContractRouter>,
    remote: Arc<RemoteServing>,
}

/// The server of one address.
struct AddressServer {
    bound_ip: IpAddr,
    _own: trail_host::OwnPort,
    stop: watch::Sender<bool>,
    accepting: OwnedTask<()>,
    connections_closed: mpsc::Receiver<()>,
}

impl AddressServer {
    /// Stops accepting, ends every open connection where it stands and waits for them to be gone.
    async fn stop(mut self) {
        self.stop.send_replace(true);
        self.accepting.value().await;
        while self.connections_closed.recv().await.is_some() {}
    }
}

#[derive(Default)]
struct ListenerState {
    blueprint: Option<Arc<Blueprint>>,
    servers: BTreeMap<RemoteListenAddress, AddressServer>,
    monitor: Option<OwnedTask<()>>,
    reconciling: bool,
    reconcile_again: bool,
    nearby_pairing_available: bool,
    /// The live announcement.
    announcement: Option<RemoteBonjourAnnouncement>,
}

pub struct RemoteHostTransport {
    options: RemoteHostTransportOptions,
    attached: OnceLock<Attached>,
    connections: Arc<RemoteConnectionRegistry>,
    limiter: Arc<RemoteConnectionLimiter>,
    advertiser: RemoteBonjourAdvertiser,
    state: Mutex<ListenerState>,
    this: Weak<RemoteHostTransport>,
}

impl RemoteHostTransport {
    pub fn new(options: RemoteHostTransportOptions) -> Arc<Self> {
        Arc::new_cyclic(|this| Self {
            limiter: RemoteConnectionLimiter::new(options.limits.clone()),
            options,
            attached: OnceLock::new(),
            connections: RemoteConnectionRegistry::new(),
            advertiser: RemoteBonjourAdvertiser::new(LOG),
            state: Mutex::new(ListenerState::default()),
            this: this.clone(),
        })
    }

    /// Names what the listener serves and the service it asks which client a certificate belongs to.
    /// Only the first call counts.
    pub fn attach(
        &self,
        application: &Arc<DaemonApplication>,
        operations: &Arc<dyn DaemonOperations>,
        service: &Arc<RemoteAccessService>,
        observation_channel: DaemonObservationChannelContext,
    ) {
        let attached = Attached {
            application: Arc::downgrade(application),
            operations: Arc::downgrade(operations),
            service: Arc::downgrade(service),
            observation_channel,
        };
        if self.attached.set(attached).is_err() {
            LOG.debug("The remote listener already serves an application", &[]);
            return;
        }
        let service = Arc::downgrade(service);
        self.advertiser.on_permission_change(move || {
            if let Some(service) = service.upgrade() {
                service.listener_changed();
            }
        });
    }

    /// Connections open right now, all addresses together.
    pub fn open_connection_count(&self) -> usize {
        self.limiter.open_connection_count()
    }

    fn state(&self) -> MutexGuard<'_, ListenerState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn blueprint(&self, identity: DaemonRemoteIdentity, port: i64) -> TrailResult<Blueprint> {
        let served = self.attached.get().and_then(|attached| {
            Some((
                attached.application.upgrade()?,
                attached.operations.upgrade()?,
                attached.service.upgrade()?,
                attached.observation_channel.clone(),
            ))
        });
        let Some((application, operations, service, observation_channel)) = served else {
            return Err(TrailError::new(TrailErrorCode::Internal, "The remote listener has no access service."));
        };
        let tls = identity.server_tls_configuration().map_err(|error| {
            LOG.error(
                "Remote listener could not prepare its TLS configuration",
                &[("error.type", LogValue::error_type(&error))],
            );
            TrailError::new(TrailErrorCode::Internal, "The daemon could not complete the operation.")
                .cause(TrailErrorCode::Internal)
        })?;
        let topics = RemoteRequestSecurityPolicy::PAIRED_OBSERVATION_TOPICS;
        Ok(Blueprint {
            identity,
            port,
            tls: TlsAcceptor::from(tls),
            application,
            operations,
            observation_channel: observation_channel
                .restricted(&topics.iter().map(|topic| (*topic).to_owned()).collect()),
            request_guard: Arc::new(DaemonRequestGuard::remote(RemoteRequestSecurityPolicy, LOG)),
            router: Arc::new(ContractRouter::standard()),
            remote: Arc::new(RemoteServing {
                service,
                connections: self.connections.clone(),
                limits: self.options.limits.clone(),
                mobile_device: self.options.mobile_device.clone(),
            }),
        })
    }

    /// Brings the servers in line with the addresses the computer has now. Returns why each address that
    /// should have a server does not (empty when all came up).
    pub async fn reconcile(&self) -> Vec<String> {
        {
            let mut state = self.state();
            if state.reconciling {
                state.reconcile_again = true;
                return Vec::new();
            }
            state.reconciling = true;
        }
        let _reconciled = OnDrop::new(|| self.state().reconciling = false);
        let mut failures;
        loop {
            failures = Vec::new();
            let blueprint = {
                let mut state = self.state();
                state.reconcile_again = false;
                state.blueprint.clone()
            };
            let Some(blueprint) = blueprint else { break };
            let wanted: BTreeSet<RemoteListenAddress> = (self.options.listen_addresses)().into_iter().collect();
            self.leave_all_but(&wanted).await;
            for address in &wanted {
                if self.state().servers.contains_key(address) {
                    continue;
                }
                match self.start_server(address, &blueprint).await {
                    Ok(server) => self.keep(address, server, &blueprint).await,
                    Err(error) => {
                        failures.push(failure_reason(&error).to_owned());
                        LOG.error(
                            "Remote listener could not start on an address",
                            &[
                                ("address", LogValue::private(&address.address)),
                                ("port", LogValue::public(blueprint.port)),
                                ("error.type", LogValue::error_type(&error)),
                            ],
                        );
                    }
                }
            }
            if !self.state().reconcile_again {
                break;
            }
        }
        let mut state = self.state();
        match state.blueprint.clone() {
            Some(blueprint) if !state.servers.is_empty() => self.advertise(&mut state, &blueprint),
            _ => self.withdraw(&mut state),
        }
        drop(state);
        if let Some(service) = self.attached.get().and_then(|attached| attached.service.upgrade()) {
            service.listener_changed();
        }
        failures
    }

    async fn leave_all_but(&self, wanted: &BTreeSet<RemoteListenAddress>) {
        let left = {
            let mut state = self.state();
            let (kept, left) =
                std::mem::take(&mut state.servers).into_iter().partition(|(address, _)| wanted.contains(address));
            state.servers = kept;
            left
        };
        let left: BTreeMap<RemoteListenAddress, AddressServer> = left;
        for (address, server) in left {
            server.stop().await;
            LOG.info("Remote listener left an address", &[("address", LogValue::private(&address.address))]);
        }
    }

    /// Keeps a server that just started, unless `stop` ran meanwhile: nothing started may outlive it.
    async fn keep(&self, address: &RemoteListenAddress, server: AddressServer, blueprint: &Arc<Blueprint>) {
        let unwanted = {
            let mut state = self.state();
            if state.blueprint.as_ref().is_some_and(|current| Arc::ptr_eq(current, blueprint)) {
                state.servers.insert(address.clone(), server);
                None
            } else {
                Some(server)
            }
        };
        if let Some(server) = unwanted {
            server.stop().await;
            return;
        }
        LOG.info(
            "Remote listener started",
            &[
                ("address", LogValue::private(&address.address)),
                ("port", LogValue::public(blueprint.port)),
                ("sources", LogValue::public(if address.allowed_sources.is_none() { "any" } else { "subnet" })),
                (
                    "subnet.prefix",
                    LogValue::public(address.allowed_sources.map_or(0, |subnet| i64::from(subnet.prefix_length))),
                ),
            ],
        );
    }

    async fn start_server(
        &self,
        address: &RemoteListenAddress,
        blueprint: &Arc<Blueprint>,
    ) -> std::io::Result<AddressServer> {
        let port = u16::try_from(blueprint.port)
            .map_err(|error| std::io::Error::new(std::io::ErrorKind::InvalidInput, error))?;
        let listener = TcpListener::bind((address.address.as_str(), port)).await?;
        let bound = listener.local_addr()?;
        let (bound_ip, own) = (bound.ip(), trail_host::OwnPort::hold(bound.port())?);
        let (stop, stopping) = watch::channel(false);
        let (connections, connections_closed) = mpsc::channel::<()>(1);
        let shared = Arc::new(ServerShared {
            operations: blueprint.operations.clone(),
            application: blueprint.application.clone(),
            observation_channel: blueprint.observation_channel.clone(),
            request_guard: blueprint.request_guard.clone(),
            // Only the local listener accepts requests to shut down or retire.
            barrier: Arc::new(DaemonShutdownResponseBarrier::new(|_| {})),
            router: blueprint.router.clone(),
            maximum_web_socket_message_bytes: usize::try_from(self.options.maximum_web_socket_message_bytes)
                .unwrap_or(usize::MAX),
            correlation_generator: crate::wire::UuidDaemonCorrelationIdGenerator,
            clock: self.options.clock.clone(),
            listener_stopping: stopping.clone(),
            stopping,
            connections,
            remote: Some(blueprint.remote.clone()),
            web_mirror: None,
        });
        let accepting = accept(listener, shared, blueprint.tls.clone(), self.limiter.clone(), address.allowed_sources);
        Ok(AddressServer { bound_ip, _own: own, stop, accepting: OwnedTask::spawn(accepting), connections_closed })
    }

    fn advertise(&self, state: &mut ListenerState, blueprint: &Blueprint) {
        if !self.options.announces {
            return;
        }
        // A network change can replace an address without ever leaving the listener empty.
        let addresses: Vec<_> = state.servers.values().map(|server| server.bound_ip).collect();
        if state.announcement.as_ref().is_some_and(|current| current.addresses == addresses) {
            return;
        }
        let version = ProtocolVersion::CURRENT;
        let announcement = RemoteBonjourAnnouncement {
            addresses,
            name: self.options.service_name.clone(),
            port: blueprint.port,
            daemon_id: blueprint.identity.daemon_id().to_owned(),
            fingerprint: blueprint.identity.fingerprint(),
            protocol_version: format!("{}.{}", version.major, version.minor),
            nearby_pairing: state.nearby_pairing_available,
        };
        state.announcement = Some(announcement.clone());
        self.advertiser.advertise(announcement);
    }

    fn withdraw(&self, state: &mut ListenerState) {
        if state.announcement.take().is_some() {
            self.advertiser.withdraw();
        }
    }

    /// Follows the network until dropped. A reconcile that began runs to its end.
    fn follow_network(&self) -> OwnedTask<()> {
        let mut changes = (self.options.network_changes)();
        let clock = self.options.clock.clone();
        let transport = self.this.clone();
        OwnedTask::spawn(async move {
            while changes.next().await.is_some() {
                clock.sleep_for(NETWORK_SETTLE_DELAY).await;
                let Some(transport) = transport.upgrade() else { return };
                run_to_completion(async move { transport.reconcile().await }).await;
            }
        })
    }
}

/// Why a server did not start on an address, for the start error's `reason`. `port_in_use` when
/// another process (a second Trail on this Mac) holds the port.
fn failure_reason(error: &std::io::Error) -> &'static str {
    if error.kind() == std::io::ErrorKind::AddrInUse { REMOTE_LISTENER_PORT_IN_USE_REASON } else { "IOError" }
}

#[async_trait]
impl RemoteListenerControlling for RemoteHostTransport {
    async fn start(&self, identity: DaemonRemoteIdentity, port: i64) -> TrailResult<()> {
        if self.state().blueprint.is_some() {
            return Ok(());
        }
        let blueprint = Arc::new(self.blueprint(identity, port)?);
        self.state().blueprint = Some(blueprint);
        let wanted = (self.options.listen_addresses)();
        let failures = self.reconcile().await;
        {
            let mut state = self.state();
            if !wanted.is_empty() && state.servers.is_empty() {
                state.blueprint = None;
                // Port in use wins: it is the one failure the caller recovers from (next port).
                let reason = failures
                    .iter()
                    .find(|reason| *reason == REMOTE_LISTENER_PORT_IN_USE_REASON)
                    .or(failures.first())
                    .map_or("no_address_bound", String::as_str);
                return Err(TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    format!("The remote listener could not start on port {port}."),
                )
                .retryable(true)
                .detail("port", port.to_string())
                .detail("reason", reason));
            }
        }
        if wanted.is_empty() {
            LOG.info("Remote listener is on with no local network to listen on; waiting for one", &[]);
        }
        let monitor = self.follow_network();
        let mut state = self.state();
        // `stop` may have run since: then nothing follows the network.
        if state.blueprint.is_some() {
            state.monitor = Some(monitor);
        }
        Ok(())
    }

    async fn stop(&self) {
        let (monitor, servers) = {
            let mut state = self.state();
            if state.blueprint.take().is_none() {
                return;
            }
            self.withdraw(&mut state);
            (state.monitor.take(), std::mem::take(&mut state.servers))
        };
        drop(monitor);
        self.connections.disconnect_all();
        for server in servers.values() {
            server.stop.send_replace(true);
        }
        for server in servers.into_values() {
            server.stop().await;
        }
    }

    async fn is_listening(&self) -> bool {
        !self.state().servers.is_empty()
    }

    async fn bound_addresses(&self) -> Vec<String> {
        self.state().servers.keys().map(|address| address.address.clone()).collect()
    }

    async fn disconnect(&self, client_id: &str) {
        self.connections.disconnect(client_id);
    }

    /// Updates the `np` entry of the live announcement; the next one starts from the new value.
    async fn set_nearby_pairing_available(&self, available: bool) {
        let mut state = self.state();
        if available == state.nearby_pairing_available {
            return;
        }
        state.nearby_pairing_available = available;
        if let Some(announcement) = &mut state.announcement {
            announcement.nearby_pairing = available;
            self.advertiser.update(announcement.clone());
        }
    }

    async fn local_network_denied(&self) -> bool {
        self.advertiser.local_network_denied()
    }
}

/// Accepts one address's connections until it stops. A connection from outside the address's
/// allowed sources, or over the limits, is closed before a byte of it is read.
async fn accept(
    listener: TcpListener,
    shared: Arc<ServerShared>,
    tls: TlsAcceptor,
    limiter: Arc<RemoteConnectionLimiter>,
    allowed_sources: Option<trail_remote::Subnet>,
) {
    let mut stopping = shared.stopping.clone();
    loop {
        let accepted = tokio::select! {
            () = until_stopping(&mut stopping) => return,
            accepted = listener.accept() => accepted,
        };
        let (stream, peer) = match accepted {
            Ok(accepted) => accepted,
            Err(error) => {
                LOG.debug("Remote connection was not accepted", &[("error", LogValue::error(&error))]);
                tokio::select! {
                    () = until_stopping(&mut stopping) => return,
                    () = shared.clock.sleep_for(Duration::from_secs(1)) => continue,
                }
            }
        };
        let source = peer.ip().to_string();
        if allowed_sources.is_some_and(|subnet| !subnet.contains(&source)) {
            LOG.debug("Remote connection refused: source outside the listener's subnet", &[]);
            continue;
        }
        let Some(permit) = limiter.admit(&source) else { continue };
        tokio::spawn(serve_connection(stream, shared.clone(), tls.clone(), permit));
    }
}

/// The TLS handshake of an admitted connection, then its requests.
async fn serve_connection(
    stream: TcpStream,
    shared: Arc<ServerShared>,
    tls: TlsAcceptor,
    permit: super::RemoteConnectionPermit,
) {
    let mut stopping = shared.stopping.clone();
    let deadline = shared.remote.as_ref().map_or_else(RemoteConnectionLimits::default, |remote| remote.limits.clone());
    let accepted = tokio::select! {
        accepted = tls.accept(stream) => accepted,
        () = shared.clock.sleep_for(deadline.handshake_deadline) => return,
        () = until_stopping(&mut stopping) => return,
    };
    let stream = match accepted {
        Ok(stream) => stream,
        Err(error) => {
            LOG.debug("Remote connection did not finish its TLS handshake", &[("error", LogValue::error(&error))]);
            return;
        }
    };
    let certificate = stream
        .get_ref()
        .1
        .peer_certificates()
        .and_then(|certificates| certificates.first())
        .map(|certificate| certificate.as_ref().to_vec());
    serve_remote_stream(stream, shared, Arc::new(RemotePeer::new(certificate, permit))).await;
}
