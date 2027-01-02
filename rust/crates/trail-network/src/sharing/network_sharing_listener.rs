//! The network sharing proxy on the local network: one server per local address of this Mac
//! (`RemoteListenAddresses`), never on every interface, and following them as the network changes.

use std::collections::{HashMap, HashSet};
use std::io;
use std::net::{IpAddr, SocketAddr};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;

use async_trait::async_trait;
use futures_util::StreamExt;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpSocket, TcpStream};
use tokio::task::{AbortHandle, JoinHandle};
use trail_base::{ContinuousRuntimeClock, OwnedTask, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};
use trail_remote::{RemoteListenAddress, RemoteListenAddresses, RemoteNetworkChanges};

use crate::network::network_direct_dns::{self, AddressClassification, Nameserver, ResolutionSource};
use crate::network::network_raw_tunnel_handler::relay_raw_tunnel;
use crate::sharing::network_sharing_request::{NetworkSharingAnswer, NetworkSharingRequest};
use crate::sharing::network_sharing_response::NetworkSharingResponse;
use crate::sharing::network_sharing_service::{
    NETWORK_SHARING_PORT_IN_USE_REASON, NetworkSharingListening, NetworkSharingService,
};

static LOG: Logger = Logger::new(Area::Daemon, "network-sharing");

const MAXIMUM_CONNECTIONS: usize = 1024;
const HEAD_DEADLINE: Duration = Duration::from_secs(10);
const CONNECT_TIMEOUT: Duration = Duration::from_secs(15);
const BACKLOG: u32 = 256;

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every critical section here leaves the state whole even if it panics.
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// What a listener is built from; `default` gives the production values.
#[derive(Clone)]
pub struct NetworkSharingListenerConfiguration {
    pub listen_addresses: Arc<dyn Fn() -> Vec<RemoteListenAddress> + Send + Sync>,
    pub network_changes: Arc<dyn Fn() -> RemoteNetworkChanges + Send + Sync>,
    /// Whether a server at this address may be relayed to.
    pub admits_server: Arc<dyn Fn(&str) -> bool + Send + Sync>,
    pub retry_delay: Duration,
    pub change_debounce: Duration,
    pub direct_dns_nameservers: Arc<dyn Fn() -> Vec<Nameserver> + Send + Sync>,
    pub direct_dns_timeout: Duration,
    pub clock: SharedClock,
}

impl Default for NetworkSharingListenerConfiguration {
    fn default() -> Self {
        Self {
            listen_addresses: Arc::new(RemoteListenAddresses::current),
            network_changes: Arc::new(RemoteListenAddresses::network_changes),
            admits_server: Arc::new(|address| !is_this_mac_only(address)),
            retry_delay: Duration::from_secs(30),
            change_debounce: Duration::from_millis(500),
            direct_dns_nameservers: Arc::new(network_direct_dns::system_nameservers),
            direct_dns_timeout: network_direct_dns::DEFAULT_TIMEOUT,
            clock: ContinuousRuntimeClock::shared(),
        }
    }
}

/// Loopback, unspecified and link-local addresses.
pub fn is_this_mac_only(address: &str) -> bool {
    let address = address.to_lowercase();
    let v4 = address.strip_prefix("::ffff:").unwrap_or(&address);
    v4.starts_with("127.")
        || v4.starts_with("0.")
        || v4.starts_with("169.254.")
        || address == "::1"
        || address == "::"
        || address.starts_with("fe80:")
}

#[derive(Clone)]
struct Relay {
    device_id: String,
    host: String,
}

struct Connection {
    abort: AbortHandle,
    relay: Option<Relay>,
}

/// The open connections, so removing a device or a domain cuts the ones it had.
#[derive(Default)]
struct Connections {
    entries: HashMap<u64, Connection>,
    count: u64,
}

impl Connections {
    fn close(&mut self, should_close: impl Fn(Option<&Relay>) -> bool) -> usize {
        let before = self.entries.len();
        self.entries.retain(|_, connection| {
            let closing = should_close(connection.relay.as_ref());
            if closing {
                connection.abort.abort();
            }
            !closing
        });
        before - self.entries.len()
    }
}

struct Running {
    port: u16,
    service: Arc<NetworkSharingService>,
}

#[derive(Default)]
struct State {
    running: Option<Running>,
    servers: HashMap<RemoteListenAddress, JoinHandle<()>>,
    monitor: Option<OwnedTask<()>>,
    /// Waits to open the addresses that did not open.
    retry: Option<OwnedTask<()>>,
}

pub struct NetworkSharingListener {
    configuration: NetworkSharingListenerConfiguration,
    connections: Arc<Mutex<Connections>>,
    state: Mutex<State>,
    me: Weak<NetworkSharingListener>,
}

impl NetworkSharingListener {
    pub fn new(configuration: NetworkSharingListenerConfiguration) -> Arc<Self> {
        Arc::new_cyclic(|me| Self {
            configuration,
            connections: Arc::default(),
            state: Mutex::default(),
            me: me.clone(),
        })
    }

    /// Brings the servers in line with the addresses this Mac has now; the errors of those that did
    /// not open.
    fn reconcile(&self, state: &mut State, is_retry: bool) -> Vec<io::Error> {
        let wanted: HashSet<RemoteListenAddress> = (self.configuration.listen_addresses)().into_iter().collect();
        state.servers.retain(|address, server| {
            let keep = wanted.contains(address);
            if !keep {
                server.abort();
            }
            keep
        });
        let mut failures = Vec::new();
        for address in &wanted {
            if state.servers.contains_key(address) {
                continue;
            }
            let Some(running) = &state.running else { return failures };
            let port = running.port;
            let fields = [("address", LogValue::private(&address.address)), ("port", LogValue::public(port))];
            let bound = bind(&address.address, port);
            match bound.and_then(|listener| Ok((listener, trail_host::OwnPort::hold(port)?))) {
                Ok((listener, own)) => {
                    let accepting = self.accept(listener, address.clone(), running.service.clone());
                    let server = tokio::spawn(async move {
                        let _own = own;
                        accepting.await;
                    });
                    state.servers.insert(address.clone(), server);
                    LOG.info("Network sharing listens on an address", &fields);
                }
                Err(error) => {
                    let [address_field, port_field] = fields;
                    let fields = [address_field, port_field, ("error", LogValue::error(&error))];
                    if is_retry {
                        LOG.debug("Network sharing still could not listen on an address", &fields);
                    } else {
                        LOG.error("Network sharing could not listen on an address", &fields);
                    }
                    failures.push(error);
                }
            }
        }
        if !failures.is_empty() {
            self.retry_later(state);
        }
        failures
    }

    fn retry_later(&self, state: &mut State) {
        let Some(running) = &state.running else { return };
        let service = running.service.clone();
        let listener = self.me.clone();
        let (clock, delay) = (self.configuration.clock.clone(), self.configuration.retry_delay);
        state.retry = Some(OwnedTask::spawn(async move {
            clock.sleep_for(delay).await;
            let Some(listener) = listener.upgrade() else { return };
            listener.reconcile(&mut lock(&listener.state), true);
            service.addresses_changed();
        }));
    }

    fn handle_network_change(&self) {
        let closed = lock(&self.connections).close(|relay| relay.is_some());
        LOG.debug("Network sharing handled a network change", &[("closedRelays", LogValue::public(closed))]);
        self.reconcile(&mut lock(&self.state), false);
    }

    fn accept(
        &self,
        listener: TcpListener,
        address: RemoteListenAddress,
        service: Arc<NetworkSharingService>,
    ) -> impl std::future::Future<Output = ()> + Send + 'static + use<> {
        let connections = self.connections.clone();
        let configuration = self.configuration.clone();
        async move {
            loop {
                let (stream, peer) = match listener.accept().await {
                    Ok(accepted) => accepted,
                    Err(error) => {
                        LOG.debug("A network sharing connection failed", &[("error", LogValue::error(&error))]);
                        // Out of descriptors, usually: wait instead of spinning.
                        configuration.clock.sleep_for(Duration::from_millis(100)).await;
                        continue;
                    }
                };
                let source = peer.ip().to_string();
                if !address.admits(&source) {
                    continue;
                }
                let mut open = lock(&connections);
                if open.entries.len() >= MAXIMUM_CONNECTIONS {
                    continue;
                }
                open.count += 1;
                let id = open.count;
                let connection = Handler {
                    id,
                    source,
                    host: address.address.clone(),
                    service: service.clone(),
                    connections: connections.clone(),
                    configuration: configuration.clone(),
                };
                // Inserted while the lock is held: the task removes itself only after that.
                let abort = tokio::spawn(connection.serve(stream)).abort_handle();
                open.entries.insert(id, Connection { abort, relay: None });
            }
        }
    }
}

fn bind(address: &str, port: u16) -> io::Result<TcpListener> {
    let ip: IpAddr = address.parse().map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "not an address"))?;
    let socket = if ip.is_ipv4() { TcpSocket::new_v4()? } else { TcpSocket::new_v6()? };
    socket.set_reuseaddr(true)?;
    // Accepted connections inherit it.
    socket.set_keepalive(true)?;
    socket.bind(SocketAddr::new(ip, port))?;
    socket.listen(BACKLOG)
}

#[async_trait]
impl NetworkSharingListening for NetworkSharingListener {
    async fn start(&self, port: u16, service: Arc<NetworkSharingService>, keeps_trying: bool) -> TrailResult<()> {
        if lock(&self.state).running.is_some() {
            self.stop().await;
        }
        let mut state = lock(&self.state);
        state.running = Some(Running { port, service: service.clone() });
        let failures = self.reconcile(&mut state, false);
        if state.servers.is_empty() && !failures.is_empty() && !keeps_trying {
            state.running = None;
            state.retry = None;
            let in_use = failures.iter().any(|error| error.kind() == io::ErrorKind::AddrInUse);
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                format!("Network sharing could not listen on port {port}."),
            )
            .retryable(true)
            .detail("reason", if in_use { NETWORK_SHARING_PORT_IN_USE_REASON } else { "listen_failed" }));
        }
        let mut changes = (self.configuration.network_changes)();
        let listener = self.me.clone();
        let (clock, debounce) = (self.configuration.clock.clone(), self.configuration.change_debounce);
        state.monitor = Some(OwnedTask::spawn(async move {
            while changes.next().await.is_some() {
                // A network change arrives as a burst; the addresses settle a moment later.
                if !debounce.is_zero() {
                    clock.sleep_for(debounce).await;
                }
                let Some(listener) = listener.upgrade() else { return };
                listener.handle_network_change();
                service.addresses_changed();
            }
        }));
        Ok(())
    }

    async fn stop(&self) {
        let servers: Vec<JoinHandle<()>> = {
            let mut state = lock(&self.state);
            state.running = None;
            state.monitor = None;
            state.retry = None;
            state.servers.drain().map(|(_, server)| server).collect()
        };
        for server in servers {
            server.abort();
            // Waited for, so the port is free once this returns.
            if let Err(error) = server.await
                && !error.is_cancelled()
            {
                LOG.debug("A network sharing server ended with a failure", &[("error", LogValue::error(&error))]);
            }
        }
        lock(&self.connections).close(|_| true);
    }

    fn bound_addresses(&self) -> Vec<String> {
        let mut addresses: Vec<String> =
            lock(&self.state).servers.keys().map(|address| address.address.clone()).collect();
        addresses.sort();
        addresses
    }

    fn has_local_network(&self) -> bool {
        !(self.configuration.listen_addresses)().is_empty()
    }

    fn close_relays(&self, should_close: &dyn Fn(&str, &str) -> bool) {
        lock(&self.connections).close(|relay| relay.is_some_and(|relay| should_close(&relay.device_id, &relay.host)));
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ConnectResolution {
    Literal,
    DirectDns,
    SystemFallback,
}

impl ConnectResolution {
    const fn as_str(self) -> &'static str {
        match self {
            Self::Literal => "literal",
            Self::DirectDns => "direct_dns",
            Self::SystemFallback => "system_fallback",
        }
    }
}

/// Removes the connection from the open ones however its task ends.
struct Registration {
    connections: Arc<Mutex<Connections>>,
    id: u64,
}

impl Drop for Registration {
    fn drop(&mut self) {
        lock(&self.connections).entries.remove(&self.id);
    }
}

/// Counts the relay closed however its task ends.
struct OpenRelay {
    service: Arc<NetworkSharingService>,
    device_id: String,
}

impl Drop for OpenRelay {
    fn drop(&mut self) {
        self.service.relay_closed(&self.device_id);
    }
}

/// Reads the head of a connection's first request, asks the service what to do with it, then
/// answers or becomes a blind relay.
struct Handler {
    id: u64,
    source: String,
    host: String,
    service: Arc<NetworkSharingService>,
    connections: Arc<Mutex<Connections>>,
    configuration: NetworkSharingListenerConfiguration,
}

impl Handler {
    async fn serve(self, mut stream: TcpStream) {
        let _registration = Registration { connections: self.connections.clone(), id: self.id };
        let head = tokio::select! {
            head = self.read_head(&mut stream) => head,
            () = self.configuration.clock.sleep_for(HEAD_DEADLINE) => return,
        };
        let Some((request, rest)) = head else { return };
        match self.service.answer(&request, &self.source, &self.host).await {
            NetworkSharingAnswer::Respond(bytes) => respond(&mut stream, &bytes).await,
            NetworkSharingAnswer::Relay { device_id, host, port, preface } => {
                self.relay(stream, Relay { device_id, host }, port, preface, rest).await;
            }
        }
    }

    /// The request and what arrived after its head; `None` once the connection was dealt with.
    async fn read_head(&self, stream: &mut TcpStream) -> Option<(NetworkSharingRequest, Vec<u8>)> {
        let mut received = Vec::new();
        let mut chunk = [0_u8; 4096];
        loop {
            let count = match stream.read(&mut chunk).await {
                Ok(0) => return None,
                Ok(count) => count,
                Err(error) => {
                    LOG.debug("A network sharing connection failed", &[("error", LogValue::error(&error))]);
                    return None;
                }
            };
            received.extend_from_slice(&chunk[..count]);
            let source = [("source", LogValue::private(&self.source))];
            // iOS tries https first to fetch the automatic proxy file: closing at once makes it go
            // on to http.
            if received.first() == Some(&0x16) {
                LOG.debug("Network sharing closed a TLS hello on the plain port", &source);
                return None;
            }
            let Some(end) = received.windows(4).position(|window| window == b"\r\n\r\n") else {
                if received.len() > NetworkSharingRequest::MAXIMUM_HEAD_BYTES {
                    LOG.debug("Network sharing refused an oversized request head", &source);
                    respond(stream, &NetworkSharingResponse::bad_request()).await;
                    return None;
                }
                continue;
            };
            let Some(request) = NetworkSharingRequest::parse(&received[..end]) else {
                LOG.debug("Network sharing refused a malformed request head", &source);
                respond(stream, &NetworkSharingResponse::bad_request()).await;
                return None;
            };
            return Some((request, received.split_off(end + 4)));
        }
    }

    async fn relay(&self, mut device: TcpStream, relay: Relay, port: u16, preface: Option<Vec<u8>>, rest: Vec<u8>) {
        if let Some(connection) = lock(&self.connections).entries.get_mut(&self.id) {
            connection.relay = Some(relay.clone());
        }
        let (mut upstream, resolution) = match self.dial(&relay.host, port).await {
            Ok(dialed) => dialed,
            Err(response) => return respond(&mut device, &response).await,
        };
        // A name that leads back into this Mac would open its private services to the device.
        let address = upstream.peer_addr().ok();
        let admitted =
            address.map(|address| address.ip().to_string()).filter(|ip| (self.configuration.admits_server)(ip));
        let Some(address) = admitted else {
            LOG.debug("Network sharing refused an upstream address", &[("host", LogValue::private(&relay.host))]);
            return respond(&mut device, &NetworkSharingResponse::refused()).await;
        };
        let classification = network_direct_dns::classify(&address);
        if resolution == ConnectResolution::SystemFallback && classification == AddressClassification::Public {
            warn_public_only(&relay.host, ResolutionSource::SystemFallback);
            return respond(&mut device, &NetworkSharingResponse::unavailable()).await;
        }
        LOG.debug(
            "Network sharing connected a relay",
            &[
                ("host", LogValue::private(&relay.host)),
                ("target", LogValue::private(&address)),
                ("port", LogValue::public(port)),
                ("resolution", LogValue::public(resolution.as_str())),
                ("classification", LogValue::public(classification.as_str())),
            ],
        );
        // The device is in use once it has a server on the other end, not while its relay is still
        // opening or was refused.
        let listed = self.service.relay_opened(&relay.device_id, &relay.host);
        let _open = OpenRelay { service: self.service.clone(), device_id: relay.device_id };
        if !listed {
            return;
        }
        let established = preface.is_none();
        let mut to_server = preface.unwrap_or_default();
        to_server.extend_from_slice(&rest);
        if let Err(error) = upstream.write_all(&to_server).await {
            LOG.debug("A network sharing relay could not start", &[("error", LogValue::error(&error))]);
            return;
        }
        if established && let Err(error) = device.write_all(NetworkSharingResponse::ESTABLISHED).await {
            LOG.debug("A network sharing relay could not start", &[("error", LogValue::error(&error))]);
            return;
        }
        relay_raw_tunnel(device, upstream, &LOG).await;
    }

    /// The connection to the server; the answer for the device when there is none.
    async fn dial(&self, host: &str, port: u16) -> Result<(TcpStream, ConnectResolution), Vec<u8>> {
        if network_direct_dns::is_ip_literal(host) {
            return self.dial_by_system(host, port, ConnectResolution::Literal).await;
        }
        let nameservers = (self.configuration.direct_dns_nameservers)();
        if nameservers.is_empty() {
            return self.dial_by_system(host, port, ConnectResolution::SystemFallback).await;
        }
        let addresses =
            network_direct_dns::resolve_direct_a(host, &nameservers, self.configuration.direct_dns_timeout).await;
        let Some(first) = addresses.first() else {
            LOG.debug(
                "Direct UDP DNS returned no A records; falling back to system resolver",
                &[("host", LogValue::private(host)), ("port", LogValue::public(port))],
            );
            return self.dial_by_system(host, port, ConnectResolution::SystemFallback).await;
        };
        if network_direct_dns::is_public_only(&addresses) {
            // A listed host is one only this Mac's network reaches. Its public address is the edge
            // that does not know the device: the device is better off failing now and retrying.
            warn_public_only(host, ResolutionSource::DirectDns);
            return Err(NetworkSharingResponse::unavailable());
        }
        LOG.debug(
            "Network sharing resolved a shared domain via direct UDP DNS",
            &[
                ("host", LogValue::private(host)),
                ("target", LogValue::private(first)),
                ("count", LogValue::public(addresses.len())),
                ("classification", LogValue::public(network_direct_dns::classify(first).as_str())),
            ],
        );
        let mut failure = None;
        for address in &addresses {
            if !(self.configuration.admits_server)(address) {
                LOG.debug(
                    "Network sharing refused a resolved server address",
                    &[("host", LogValue::private(host)), ("target", LogValue::private(address))],
                );
                return Err(NetworkSharingResponse::refused());
            }
            match self.connect(address, port).await {
                Ok(upstream) => return Ok((upstream, ConnectResolution::DirectDns)),
                Err(error) => failure = Some(error),
            }
        }
        Err(unreachable(failure))
    }

    async fn dial_by_system(
        &self,
        host: &str,
        port: u16,
        resolution: ConnectResolution,
    ) -> Result<(TcpStream, ConnectResolution), Vec<u8>> {
        match self.connect(host, port).await {
            Ok(upstream) => Ok((upstream, resolution)),
            Err(error) => Err(unreachable(Some(error))),
        }
    }

    /// Resolves with the system when `host` is a name, and tries its addresses in order.
    async fn connect(&self, host: &str, port: u16) -> io::Result<TcpStream> {
        let attempt = async {
            let mut failure = io::Error::new(io::ErrorKind::NotFound, "the name has no address");
            for address in tokio::net::lookup_host((host, port)).await? {
                let socket = if address.is_ipv4() { TcpSocket::new_v4()? } else { TcpSocket::new_v6()? };
                socket.set_keepalive(true)?;
                match socket.connect(address).await {
                    Ok(stream) => return Ok(stream),
                    Err(error) => failure = error,
                }
            }
            Err(failure)
        };
        tokio::select! {
            connected = attempt => connected,
            () = self.configuration.clock.sleep_for(CONNECT_TIMEOUT) => {
                Err(io::Error::new(io::ErrorKind::TimedOut, "the server did not answer"))
            }
        }
    }
}

fn unreachable(error: Option<io::Error>) -> Vec<u8> {
    if let Some(error) = error {
        LOG.debug("Network sharing could not reach a server", &[("error", LogValue::error(&error))]);
    }
    NetworkSharingResponse::unavailable()
}

fn warn_public_only(host: &str, resolution: ResolutionSource) {
    LOG.warning(
        "Shared domain resolved only to public addresses",
        &[
            ("host", LogValue::private(host)),
            ("classification", LogValue::public(AddressClassification::Public.as_str())),
            ("resolution", LogValue::public(resolution.as_str())),
        ],
    );
}

async fn respond(stream: &mut TcpStream, bytes: &[u8]) {
    let written = async {
        stream.write_all(bytes).await?;
        stream.shutdown().await
    };
    if let Err(error) = written.await {
        LOG.debug("A network sharing answer could not be written", &[("error", LogValue::error(&error))]);
    }
}
