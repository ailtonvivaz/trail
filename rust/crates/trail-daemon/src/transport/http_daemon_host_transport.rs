//! The daemon's HTTP/1.1 server, on loopback, on the web mirror's listener and on the remote one: REST operations through the request guard, and
//! WebSocket upgrades for the channels. A request outside the contract answers `404` with an empty
//! body; an operation the daemon does not serve answers `503 capability_unavailable` after the
//! guard. Every routed response names the server `Trail`.
//!
//! Only the first request of a connection may become a WebSocket: one the daemon declines answers
//! `400` and the connection closes. A later request asking for `Upgrade: websocket` is sent back to
//! open a connection of its own with `307` to the same target.

use std::collections::HashMap;
use std::convert::Infallible;
use std::net::Ipv4Addr;
use std::pin::Pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use hyper::body::{Body as _, Incoming};
use hyper::header::{self, HeaderMap, HeaderName, HeaderValue};
use hyper::server::conn::http1;
use hyper::service::service_fn;
use hyper::{Method, Request, Response, StatusCode};
use hyper_util::rt::{TokioIo, TokioTimer};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{Notify, mpsc, oneshot, watch};
use tokio_tungstenite::tungstenite::handshake::derive_accept_key;
use trail_api::ProtocolVersion;
use trail_base::{DeviceId, OwnedTask, SharedClock, TrailError, TrailErrorCode, TrailResult, run_to_completion};
use trail_daemon_application::DaemonApplication;
use trail_daemon_operations::{OperationBody, OperationFailure, OperationReply, OperationRequest};
use trail_device::DeviceSelectionScope;
use trail_logging::{Area, LogValue, Logger};
use trail_remote::x509::read_certificate;
use trail_remote::{
    DaemonRemoteIdentity, DaemonRemoteRequest, DaemonRemoteRequestCaller, RemoteAccessService,
    RemoteConnectionRegistration, RemoteConnectionRegistry,
};
use trail_runtime::SessionClientKind;
use trail_stream::ScreenStreamLimits;
use trail_wire::ResponseHeaders;

use super::daemon_web_socket::{ClosePhase, DaemonWebSocket, NORMAL_CLOSURE, WebSocketError, WebSocketMessage};
use super::foreign_device_channel::{ChannelOwner, serve_foreign_channel};
use super::log_follow_connection::serve_log_follow;
use super::network_event_connection::serve_network_events;
use super::screen_stream_connection::{ScreenStreamEnding, serve_screen_stream};
use super::session_hold_connection::serve_session_hold;
use super::web_mirror_host_transport::WebMirrorServing;
use super::{
    ContractOperation, ContractQueryItem, ContractRouter, DaemonCallConfirmationMiddleware,
    DaemonCallerCancellationMiddleware, DaemonHostTransportOptions, DaemonOperations,
    DaemonScreenStreamOutboundMailbox, DaemonScreenStreamOutboundSequencer, DaemonShutdownResponseBarrier,
    DaemonShutdownTask, DaemonTransportFailure, RemoteConnectionLimits, RemoteConnectionPermit, not_served_error,
};
use crate::infrastructure::MobileDeviceList;
use crate::observations::DaemonObservationChannelContext;
use crate::wire::{
    DaemonCorrelationIdGenerating, DaemonHandlerFailure, DaemonLogFollowWireSession, DaemonLogFollowWireSessionOptions,
    DaemonNetworkEventWireProtocol, DaemonNetworkEventWireSession, DaemonNetworkEventWireSessionOptions,
    DaemonObservationChannelProtocol, DaemonObservationChannelWireSession, DaemonObservationChannelWireSessionOptions,
    DaemonRequestGuard, DaemonScreenStreamOutbound, DaemonScreenStreamWireProtocol, DaemonScreenStreamWireSession,
    DaemonScreenStreamWireSessionOptions, DaemonSessionHoldWireSession, DaemonSessionHoldWireSessionOptions,
    DaemonWireBody, DaemonWireHeaders, DaemonWireProtocol, DaemonWireRequestContext, DaemonWireResponse,
    ScreenStreamWireCodec, UuidDaemonCorrelationIdGenerator, header_value, protocol_header, wire_json_pretty,
};

static LOG: Logger = Logger::new(Area::Daemon, "transport");
static WEB_SOCKET_LOG: Logger = Logger::new(Area::Daemon, "transport.websocket");

/// How long a closing WebSocket waits for the client's close before the connection drops.
const WEB_SOCKET_CLOSE_TIMEOUT: Duration = Duration::from_secs(15);

enum ControlEvent {
    Listening,
    StartupFailed(TrailError),
    ShutdownRequested(DaemonShutdownTask),
}

enum TaskOutcome {
    ListenerStopped,
    ShutdownComplete,
}

/// The WebSocket channels of `Contracts/websocket.yaml`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum DaemonWebSocketChannel {
    SessionHolds,
    LogFollows,
    NetworkEvents,
    Observations,
    ScreenStreams,
}

impl DaemonWebSocketChannel {
    pub const ALL: [Self; 5] =
        [Self::SessionHolds, Self::LogFollows, Self::NetworkEvents, Self::Observations, Self::ScreenStreams];

    /// The channel's name in the contract.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::SessionHolds => "sessionHolds",
            Self::LogFollows => "logFollows",
            Self::NetworkEvents => "networkEvents",
            Self::Observations => "observations",
            Self::ScreenStreams => "screenStreams",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|channel| channel.as_str() == raw)
    }

    pub fn path(self) -> &'static str {
        match self {
            Self::SessionHolds => "/v0/session-holds",
            Self::LogFollows => "/v0/log-follows",
            Self::NetworkEvents => "/v0/network-events",
            Self::Observations => "/v0/observations",
            Self::ScreenStreams => "/v0/screen-streams",
        }
    }

    /// The channel a raw request path names, empty parts ignored.
    pub fn resolve(path: &str) -> Option<Self> {
        let components: Vec<&str> = path.split('/').filter(|part| !part.is_empty()).collect();
        Self::ALL
            .into_iter()
            .find(|channel| channel.path().split('/').filter(|part| !part.is_empty()).eq(components.iter().copied()))
    }

    fn rejection_message(self) -> &'static str {
        match self {
            Self::SessionHolds => "WebSocket upgrade rejected at the daemon request guard",
            Self::LogFollows => "Log follow WebSocket upgrade rejected at the daemon request guard",
            Self::NetworkEvents => "Network event WebSocket upgrade rejected",
            Self::Observations => "Observation channel WebSocket upgrade rejected",
            Self::ScreenStreams => "Screen stream WebSocket upgrade rejected at the daemon request guard",
        }
    }

    /// The channel's own check of the version the guard selected.
    fn validate(self, selected: ProtocolVersion) -> TrailResult<()> {
        match self {
            Self::Observations => DaemonObservationChannelProtocol::validate(selected),
            Self::NetworkEvents => DaemonNetworkEventWireProtocol::validate(selected),
            Self::ScreenStreams => DaemonScreenStreamWireProtocol::validate(selected),
            Self::SessionHolds | Self::LogFollows => Ok(()),
        }
    }
}

/// The WebSocket handshake a request asks for: `websocket` among its `Upgrade` tokens, one
/// `Sec-WebSocket-Key` and one `Sec-WebSocket-Version: 13`. A request without all three is served
/// as plain HTTP.
fn web_socket_key(headers: &HeaderMap) -> Option<String> {
    let tokens = |name: &str| -> Vec<String> {
        headers
            .get_all(name)
            .iter()
            .flat_map(|value| {
                String::from_utf8_lossy(value.as_bytes())
                    .split(',')
                    .filter(|part| !part.is_empty())
                    .map(|part| part.trim().to_owned())
                    .collect::<Vec<_>>()
            })
            .collect()
    };
    if !tokens(header::UPGRADE.as_str()).iter().any(|token| token.eq_ignore_ascii_case("websocket")) {
        return None;
    }
    let key = tokens(header::SEC_WEBSOCKET_KEY.as_str());
    let version = tokens(header::SEC_WEBSOCKET_VERSION.as_str());
    match (key.as_slice(), version.as_slice()) {
        ([key], [version]) if version == "13" => Some(key.clone()),
        _ => None,
    }
}

/// What one listener serves and how it stops.
#[derive(Clone)]
pub(super) struct ServerShared {
    pub(super) operations: Arc<dyn DaemonOperations>,
    pub(super) application: Arc<DaemonApplication>,
    pub(super) observation_channel: DaemonObservationChannelContext,
    pub(super) request_guard: Arc<DaemonRequestGuard>,
    pub(super) barrier: Arc<DaemonShutdownResponseBarrier>,
    pub(super) router: Arc<ContractRouter>,
    pub(super) maximum_web_socket_message_bytes: usize,
    pub(super) correlation_generator: UuidDaemonCorrelationIdGenerator,
    pub(super) clock: SharedClock,
    /// The listener is stopping: nothing more is written on any connection.
    pub(super) listener_stopping: watch::Receiver<bool>,
    /// What serves with this is to end: the listener is stopping or, for the WebSocket of a paired
    /// client, that client was revoked.
    pub(super) stopping: watch::Receiver<bool>,
    /// Every live connection holds a clone; the listener has stopped once none is left.
    pub(super) connections: mpsc::Sender<()>,
    /// Set on the remote listener.
    pub(super) remote: Option<Arc<RemoteServing>>,
    /// Set on the web mirror's listener.
    pub(super) web_mirror: Option<Arc<WebMirrorServing>>,
}

/// What the remote listener asks about its clients.
pub(super) struct RemoteServing {
    pub(super) service: Arc<RemoteAccessService>,
    /// The open WebSockets of each paired client.
    pub(super) connections: Arc<RemoteConnectionRegistry>,
    pub(super) limits: RemoteConnectionLimits,
    pub(super) mobile_device: Option<super::MobileDeviceLookup>,
}

/// A pairing submission is a CSR and a few short strings.
const UNPAIRED_BODY_LIMIT: usize = 16 * 1024;
/// Every operation a paired device may call takes a small JSON body.
const PAIRED_BODY_LIMIT: usize = 256 * 1024;
/// So does every operation of the mirror page.
const WEB_MIRROR_BODY_LIMIT: usize = 256 * 1024;

impl RemoteServing {
    /// Who sends the requests of this connection, asked for each one: a client revoked meanwhile is
    /// no longer paired.
    fn caller(&self, peer: &RemotePeer) -> DaemonRemoteRequestCaller {
        let source_address = Some(peer.permit.source().to_owned());
        let unpaired = DaemonRemoteRequestCaller { client: None, source_address: source_address.clone() };
        let Some(certificate) = &peer.certificate else { return unpaired };
        let Some(certificate) = read_certificate(certificate) else {
            LOG.debug("Remote client certificate could not be read", &[]);
            return unpaired;
        };
        // TLS already checked the dates; this refuses a certificate valid for longer than the daemon
        // issues (one from before certificates were short).
        if !DaemonRemoteIdentity::accepts_client_validity(certificate.not_before, certificate.not_after) {
            LOG.debug("Remote client certificate outlives the allowed validity; the device pairs again", &[]);
            return unpaired;
        }
        let client = self.service.paired_client(&certificate.subject_public_key_info);
        DaemonRemoteRequestCaller { client, source_address }
    }
}

/// The other end of one connection to the remote listener.
pub(super) struct RemotePeer {
    /// The client certificate TLS verified, DER; a device that is pairing has none.
    certificate: Option<Vec<u8>>,
    /// The connection's place among the open ones, kept for as long as it is open.
    permit: RemoteConnectionPermit,
    first_request: Notify,
}

impl RemotePeer {
    pub(super) fn new(certificate: Option<Vec<u8>>, permit: RemoteConnectionPermit) -> Self {
        Self { certificate, permit, first_request: Notify::new() }
    }

    /// A request was decoded and its body read (or a WebSocket upgrade was): the connection is a
    /// real client, not a stalled one.
    fn request_received(&self) {
        self.first_request.notify_one();
    }

    /// Resolves when no request arrives within `deadline`.
    async fn stalled(&self, deadline: Duration, clock: &SharedClock) {
        tokio::select! {
            () = self.first_request.notified() => std::future::pending().await,
            () = clock.sleep_for(deadline) => {}
        }
    }
}

/// A request's body: still arriving on loopback; already read, under a cap, on the other
/// listeners.
enum RequestBody {
    Arriving(Incoming),
    Read(Vec<u8>),
}

impl ServerShared {
    /// Held by a connection for as long as it is open.
    fn connection_guard(&self) -> mpsc::Sender<()> {
        self.connections.clone()
    }
}

/// Serves until the daemon shuts down; see [`super::DaemonHostTransport::run`].
pub(crate) async fn run_available_host_transport(options: DaemonHostTransportOptions) -> TrailResult<()> {
    let DaemonHostTransportOptions {
        application,
        operations,
        observation_channel,
        token,
        port,
        maximum_web_socket_message_bytes,
        logger,
        clock,
        termination_requests,
        on_listening,
        on_shutdown_requested,
    } = options;
    let request_guard = Arc::new(DaemonRequestGuard::new(token, logger));
    let (control, mut control_events) = mpsc::unbounded_channel::<ControlEvent>();
    let barrier_control = control.clone();
    let barrier = Arc::new(DaemonShutdownResponseBarrier::new(move |task| {
        // The control loop outlives every request that can release the barrier.
        let _ = barrier_control.send(ControlEvent::ShutdownRequested(task));
    }));

    // A process signal joins the listener's shutdown path; only the first one matters.
    let termination_relay = termination_requests.map(|mut requests| {
        let application = application.clone();
        let control = control.clone();
        OwnedTask::spawn(async move {
            if let Some(request) = requests.recv().await {
                logger.info(
                    "Daemon termination requested by process signal",
                    &[("signal", LogValue::private(&request.signal))],
                );
                // The control loop outlives this relay.
                let _ = control.send(ControlEvent::ShutdownRequested(application.begin_shutdown()));
            }
        })
    });

    let (stop, stopping) = watch::channel(false);
    let (connections, mut connections_closed) = mpsc::channel::<()>(1);
    let bind_port = u16::try_from(port).unwrap_or(0);
    let outcome: Result<(TaskOutcome, Option<OwnedTask<()>>), DaemonTransportFailure> = async {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, bind_port))
            .await
            .map_err(|error| DaemonTransportFailure::other("IOError", &error))?;
        let shared = Arc::new(ServerShared {
            operations,
            application: application.clone(),
            observation_channel,
            request_guard,
            barrier,
            router: Arc::new(ContractRouter::standard()),
            maximum_web_socket_message_bytes: usize::try_from(maximum_web_socket_message_bytes).unwrap_or(usize::MAX),
            correlation_generator: UuidDaemonCorrelationIdGenerator,
            clock: clock.clone(),
            listener_stopping: stopping.clone(),
            stopping,
            connections,
            remote: None,
            web_mirror: None,
        });
        let listening_port = listener.local_addr().ok().map(|address| address.port());
        let _own = listening_port
            .map(trail_host::OwnPort::hold)
            .transpose()
            .map_err(|error| DaemonTransportFailure::other("IOError", &error))?;
        let (announced, accepting) = oneshot::channel();
        let mut server = OwnedTask::spawn(serve(listener, shared.clone(), accepting));
        let running = announce_listening(shared, listening_port, on_listening, control.clone(), logger);
        let control_loop = async {
            running.await;
            let mut announced = Some(announced);
            while let Some(event) = control_events.recv().await {
                match event {
                    ControlEvent::Listening => {
                        if let Some(announced) = announced.take() {
                            // The listener owns the receiver until it stops.
                            let _ = announced.send(());
                        }
                    }
                    ControlEvent::StartupFailed(error) => return Err(DaemonTransportFailure::Trail(error)),
                    ControlEvent::ShutdownRequested(task) => {
                        task.await;
                        return Ok(TaskOutcome::ShutdownComplete);
                    }
                }
            }
            Err(DaemonTransportFailure::Cancelled)
        };
        let outcome = tokio::select! {
            stopped = &mut server => match stopped {
                Some(()) => return Ok((TaskOutcome::ListenerStopped, None)),
                None => Err(DaemonTransportFailure::Cancelled),
            },
            outcome = control_loop => outcome,
        };
        match outcome {
            Ok(outcome) => Ok((outcome, Some(server))),
            Err(failure) => {
                stop_listener(&stop, Some(server)).await;
                Err(failure)
            }
        }
    }
    .await;

    let result = match outcome {
        Ok((TaskOutcome::ShutdownComplete, server)) => {
            stop_listener(&stop, server).await;
            Ok(())
        }
        Ok((TaskOutcome::ListenerStopped, server)) => {
            stop_listener(&stop, server).await;
            application.begin_shutdown().await;
            Ok(())
        }
        Err(failure) => {
            logger.error(
                "Daemon host transport failed before orderly shutdown",
                &[
                    ("error.type", LogValue::public(failure.type_name())),
                    ("error", LogValue::private(failure.description())),
                ],
            );
            application.begin_shutdown().await;
            Err(failure.public_error())
        }
    };
    // Every connection and every operation running to its end holds a sender; `recv` answers
    // `None` once the last one is gone.
    stop.send_replace(true);
    while connections_closed.recv().await.is_some() {}
    drop(termination_relay);
    on_shutdown_requested().await;
    result
}

/// Configures the guard for the bound port and reports the listener ready, or why it is not.
async fn announce_listening(
    shared: Arc<ServerShared>,
    listening_port: Option<u16>,
    on_listening: super::DaemonListeningHandler,
    control: mpsc::UnboundedSender<ControlEvent>,
    logger: Logger,
) {
    let Some(listening_port) = listening_port else {
        // The control loop is the receiver of this event and is running.
        let _ = control.send(ControlEvent::StartupFailed(
            TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The daemon listener did not expose its bound port.",
            )
            .retryable(true),
        ));
        return;
    };
    let configured = shared.request_guard.configure(i64::from(listening_port)).map_err(DaemonTransportFailure::from);
    drop(shared);
    let setup = match configured {
        Ok(()) => on_listening(listening_port).await,
        Err(failure) => Err(failure),
    };
    let event = match setup {
        Ok(()) => ControlEvent::Listening,
        Err(failure) => {
            logger.error(
                "Daemon listener setup failed after binding loopback",
                &[("error.type", LogValue::public(failure.type_name()))],
            );
            ControlEvent::StartupFailed(failure.public_error())
        }
    };
    // The control loop is the receiver of this event and is running.
    let _ = control.send(event);
}

/// Stops accepting connections and ends every open one where it stands: a request in flight gets
/// no answer and a WebSocket closes without a close frame.
async fn stop_listener(stop: &watch::Sender<bool>, server: Option<OwnedTask<()>>) {
    stop.send_replace(true);
    if let Some(server) = server {
        server.value().await;
    }
}

/// Returns once the listener is stopping.
pub(super) async fn until_stopping(stopping: &mut watch::Receiver<bool>) {
    // The sender lives in the transport for as long as anything is served.
    let _ = stopping.wait_for(|stopping| *stopping).await;
}

/// Accepts connections once the listener has been announced, until it stops.
pub(super) async fn serve(listener: TcpListener, shared: Arc<ServerShared>, announced: oneshot::Receiver<()>) {
    let mut stopping = shared.stopping.clone();
    tokio::select! {
        () = until_stopping(&mut stopping) => return,
        announced = announced => {
            if announced.is_err() {
                return;
            }
        }
    }
    loop {
        tokio::select! {
            () = until_stopping(&mut stopping) => return,
            accepted = listener.accept() => match accepted {
                Ok((stream, _)) => {
                    tokio::spawn(serve_connection(stream, shared.clone()));
                }
                Err(error) => {
                    LOG.debug("Loopback connection was not accepted", &[("error", LogValue::error(&error))]);
                    shared.clock.sleep_for(Duration::from_secs(1)).await;
                }
            },
        }
    }
}

async fn serve_connection(stream: TcpStream, shared: Arc<ServerShared>) {
    let open = shared.connection_guard();
    let mut stopping = shared.stopping.clone();
    let service_shared = shared.clone();
    let first_request = AtomicBool::new(true);
    let service = service_fn(move |request: Request<Incoming>| {
        let shared = service_shared.clone();
        let first = first_request.swap(false, Ordering::Relaxed);
        async move { Ok::<_, Infallible>(handle(shared, None, request, first).await) }
    });
    let connection =
        http1::Builder::new().title_case_headers(true).serve_connection(TokioIo::new(stream), service).with_upgrades();
    tokio::select! {
        served = connection => {
            if let Err(error) = served {
                LOG.debug("Loopback connection ended with an error", &[("error", LogValue::error(&error))]);
            }
        }
        () = until_stopping(&mut stopping) => {}
    }
    drop(shared);
    drop(open);
}

/// Serves the requests of one connection to the remote listener, whose TLS handshake is done.
/// It closes when the first request takes too long or the connection stays idle.
pub(super) async fn serve_remote_stream<S>(stream: S, shared: Arc<ServerShared>, peer: Arc<RemotePeer>)
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let open = shared.connection_guard();
    let limits = shared.remote.as_ref().map_or_else(RemoteConnectionLimits::default, |remote| remote.limits.clone());
    let mut stopping = shared.stopping.clone();
    let service_shared = shared.clone();
    let service_peer = peer.clone();
    let first_request = AtomicBool::new(true);
    let service = service_fn(move |request: Request<Incoming>| {
        let shared = service_shared.clone();
        let peer = service_peer.clone();
        let first = first_request.swap(false, Ordering::Relaxed);
        async move { Ok::<_, Infallible>(handle(shared, Some(peer), request, first).await) }
    });
    let connection = http1::Builder::new()
        .title_case_headers(true)
        .timer(TokioTimer::new())
        .header_read_timeout(limits.idle_timeout)
        .serve_connection(TokioIo::new(stream), service)
        .with_upgrades();
    tokio::select! {
        served = connection => {
            if let Err(error) = served {
                LOG.debug("Remote connection ended with an error", &[("error", LogValue::error(&error))]);
            }
        }
        () = peer.stalled(limits.first_request_deadline, &shared.clock) => {
            LOG.debug("Remote connection closed: no request arrived in time", &[]);
        }
        () = until_stopping(&mut stopping) => {}
    }
    drop(shared);
    drop(open);
}

/// The body of a request to the remote listener, read before anything looks at the request: the
/// pairing operations answer devices nobody has paired yet, so it has a cap (`413`) and a deadline
/// (`408`).
async fn read_remote_body(
    shared: &ServerShared,
    limits: &RemoteConnectionLimits,
    body: Incoming,
    limit: usize,
) -> Result<Vec<u8>, StatusCode> {
    tokio::select! {
        read = collect_body(body, limit) => read.map_err(|failure| match failure {
            BodyFailure::TooLarge => StatusCode::PAYLOAD_TOO_LARGE,
            BodyFailure::Transport => StatusCode::BAD_REQUEST,
        }),
        () = shared.clock.sleep_for(limits.body_read_deadline) => Err(StatusCode::REQUEST_TIMEOUT),
    }
}

async fn handle(
    shared: Arc<ServerShared>,
    peer: Option<Arc<RemotePeer>>,
    mut request: Request<Incoming>,
    first_request: bool,
) -> DaemonWireResponse {
    if let Some(web_mirror) = &shared.web_mirror {
        let own = web_mirror.page(&request).or_else(|| web_mirror.download(&request, &shared.application));
        if let Some(mut page) = own {
            WebMirrorServing::protect(page.headers_mut());
            return page;
        }
        WebMirrorServing::complete(request.headers_mut());
    }
    let remote = shared.remote.clone().zip(peer);
    let caller = remote.as_ref().map(|(remote, peer)| remote.caller(peer));
    if first_request && let Some(key) = web_socket_key(request.headers()) {
        let peer = remote.map(|(_, peer)| peer);
        // An upgrade request was decoded: no body to wait for.
        if let Some(peer) = &peer {
            peer.request_received();
        }
        let upgrading = upgrade(&shared, peer, caller.clone(), &key, request);
        return DaemonRemoteRequest::with_caller(caller, upgrading).await;
    }
    if header_value(request.headers(), header::UPGRADE.as_str()).as_deref() == Some("websocket") {
        return redirect_upgrade(&request);
    }
    let (parts, body) = request.into_parts();
    let body = match &remote {
        None if shared.web_mirror.is_some() => match collect_body(body, WEB_MIRROR_BODY_LIMIT).await {
            Ok(body) => RequestBody::Read(body),
            Err(BodyFailure::TooLarge) => return empty_response(StatusCode::PAYLOAD_TOO_LARGE),
            Err(BodyFailure::Transport) => return empty_response(StatusCode::BAD_REQUEST),
        },
        None => RequestBody::Arriving(body),
        Some((remote, peer)) => {
            let paired = caller.as_ref().is_some_and(|caller| caller.client.is_some());
            let limit = if paired { PAIRED_BODY_LIMIT } else { UNPAIRED_BODY_LIMIT };
            match read_remote_body(&shared, &remote.limits, body, limit).await {
                Ok(body) => {
                    peer.request_received();
                    RequestBody::Read(body)
                }
                Err(status) => return empty_response(status),
            }
        }
    };
    let web_mirror = shared.web_mirror.is_some();
    let mut response = route(shared, caller, Request::from_parts(parts, body)).await;
    if web_mirror {
        WebMirrorServing::protect(response.headers_mut());
    }
    response.headers_mut().insert(header::SERVER, HeaderValue::from_static("Trail"));
    response
}

/// A WebSocket upgrade the daemon declines: `400`, and the connection closes.
fn failed_upgrade() -> DaemonWireResponse {
    let mut response = empty_response(StatusCode::BAD_REQUEST);
    let headers = response.headers_mut();
    headers.insert(header::CONNECTION, HeaderValue::from_static("close"));
    headers.insert(header::CONTENT_LENGTH, HeaderValue::from_static("0"));
    response
}

/// An upgrade asked on a connection that already served a request: the client is sent to the same
/// target, to ask again on a connection of its own.
fn redirect_upgrade(request: &Request<Incoming>) -> DaemonWireResponse {
    let mut location = request.uri().path().to_owned();
    if let Some(query) = request.uri().query().filter(|query| !query.is_empty()) {
        location.push('?');
        location.push_str(query);
    }
    let mut response = Response::new(DaemonWireBody::empty_of_undeclared_length());
    *response.status_mut() = StatusCode::TEMPORARY_REDIRECT;
    let headers = response.headers_mut();
    headers.insert(header::CONNECTION, HeaderValue::from_static("close"));
    if let Ok(location) = HeaderValue::from_str(&location) {
        headers.insert(header::LOCATION, location);
    }
    response
}

async fn route(
    shared: Arc<ServerShared>,
    caller: Option<DaemonRemoteRequestCaller>,
    request: Request<RequestBody>,
) -> DaemonWireResponse {
    let method = request.method().as_str().to_owned();
    let path = request.uri().path().to_owned();
    let Some(route) = shared.router.route(&method, &path) else {
        return empty_response(StatusCode::NOT_FOUND);
    };
    let operation = route.operation;
    let parameters: Vec<(&'static str, String)> =
        route.parameters.iter().map(|(name, raw)| (*name, (*raw).to_owned())).collect();
    let headers = request.headers().clone();
    let serving = shared.clone();
    let work = async move {
        let serving_operation = serve_operation(serving, operation, parameters, headers.clone(), request);
        let confirming = DaemonCallConfirmationMiddleware::scope(&headers, serving_operation);
        // Set inside the operation's own task: the caller does not cross into a spawned one.
        DaemonRemoteRequest::with_caller(caller, confirming).await
    };
    if DaemonCallerCancellationMiddleware::is_caller_scoped(&method, &path) {
        work.await
    } else {
        // The operation keeps the listener from finishing its stop until it ends.
        let open = shared.connection_guard();
        run_to_completion(async move {
            let response = work.await;
            drop(open);
            response
        })
        .await
    }
}

pub(super) fn empty_response(status: StatusCode) -> DaemonWireResponse {
    let mut response = Response::new(DaemonWireBody::empty());
    *response.status_mut() = status;
    response
}

/// An operation's response as the contract's runtime writes it.
enum OperationOutput {
    /// What the operation answered.
    Reply { status: u16, headers: ResponseHeaders, body: OperationBody, protocol_version: ProtocolVersion },
    /// A Trail error, as the error envelope: pretty JSON with sorted keys.
    Failure { status: StatusCode, body: String, protocol_version: ProtocolVersion },
}

impl OperationOutput {
    /// The media type of the body, which the request's `Accept` must allow; none for an empty body.
    fn content_type(&self) -> Option<&str> {
        match self {
            Self::Reply { body: OperationBody::Empty, .. } => None,
            Self::Reply { body: OperationBody::Json(_), .. } | Self::Failure { .. } => Some("application/json"),
            Self::Reply { body: OperationBody::Bytes { content_type, .. }, .. } => Some(content_type),
        }
    }

    fn into_response(self) -> Result<DaemonWireResponse, DaemonHandlerFailure> {
        match self {
            Self::Reply { status, headers, body, protocol_version } => {
                let (content_type, bytes) = match body {
                    OperationBody::Empty => (None, Vec::new()),
                    OperationBody::Json(value) => (
                        Some("application/json; charset=utf-8".to_owned()),
                        wire_json_pretty(&value).map_err(|_| DaemonHandlerFailure::ResponseMismatch)?.into_bytes(),
                    ),
                    OperationBody::Bytes { content_type, data } => (Some(content_type), data),
                };
                let mut response = Response::new(DaemonWireBody::from_bytes(bytes));
                *response.status_mut() =
                    StatusCode::from_u16(status).map_err(|_| DaemonHandlerFailure::ResponseMismatch)?;
                let fields = response.headers_mut();
                if let Some(content_type) = content_type {
                    let value =
                        HeaderValue::from_str(&content_type).map_err(|_| DaemonHandlerFailure::ResponseMismatch)?;
                    fields.insert(header::CONTENT_TYPE, value);
                }
                for (name, value) in headers {
                    // The listener writes the length and the protocol version itself, once.
                    if name.eq_ignore_ascii_case(header::CONTENT_LENGTH.as_str())
                        || name.eq_ignore_ascii_case(DaemonWireHeaders::PROTOCOL_VERSION)
                    {
                        continue;
                    }
                    let name =
                        HeaderName::from_bytes(name.as_bytes()).map_err(|_| DaemonHandlerFailure::ResponseMismatch)?;
                    let value = HeaderValue::from_str(&value).map_err(|_| DaemonHandlerFailure::ResponseMismatch)?;
                    fields.insert(name, value);
                }
                fields.insert(DaemonWireHeaders::PROTOCOL_VERSION, protocol_header(protocol_version));
                Ok(response)
            }
            Self::Failure { status, body, protocol_version } => {
                let mut response = Response::new(DaemonWireBody::from_bytes(body));
                *response.status_mut() = status;
                let fields = response.headers_mut();
                fields.insert(header::CONTENT_TYPE, HeaderValue::from_static("application/json; charset=utf-8"));
                fields.insert(DaemonWireHeaders::PROTOCOL_VERSION, protocol_header(protocol_version));
                Ok(response)
            }
        }
    }
}

/// The correlation id and protocol version a handler answers with.
#[derive(Debug, Clone)]
struct RequestContext {
    correlation_id: String,
    protocol_version: ProtocolVersion,
}

/// An admitted request as its operation reads it.
struct OperationInput {
    path: HashMap<String, String>,
    query: HashMap<String, String>,
    body: Vec<u8>,
}

async fn serve_operation(
    shared: Arc<ServerShared>,
    operation: &'static ContractOperation,
    parameters: Vec<(&'static str, String)>,
    headers: HeaderMap,
    request: Request<RequestBody>,
) -> DaemonWireResponse {
    let guard_headers = headers.clone();
    shared
        .request_guard
        .intercept(&guard_headers, operation.operation_id, async {
            // Reserve before reading a request body and until the reply leaves the handler, even
            // for operations that run to completion after the client disconnects.
            let permit = match operation.operation_id {
                "shutdownDaemon" | "retireDaemon" => None,
                _ => Some(shared.application.admit_work()?),
            };
            let query = request.uri().query().map(str::to_owned);
            let input = read_input(operation, &parameters, query.as_deref(), &headers, request.into_body()).await?;
            let Some(permit) = permit else {
                if !accept_header_allows(&headers, "application/json") {
                    return Err(DaemonHandlerFailure::ResponseMismatch);
                }
                let context = request_context(&shared, &headers)?;
                // Old clients used shutdown to replace a daemon. Only an unambiguous stop
                // on that route may interrupt work. The retirement route is always conditional.
                let only_if_idle = match (
                    operation.operation_id,
                    header_value(&headers, DaemonWireHeaders::SHUTDOWN_INTENT).as_deref(),
                ) {
                    ("retireDaemon", _) | ("shutdownDaemon", None) => true,
                    ("shutdownDaemon", Some("stop")) => false,
                    _ => return Err(DaemonHandlerFailure::RequestMismatch),
                };
                return shutdown_daemon(&shared, &context, only_if_idle);
            };
            let output = answer(&shared, operation, &headers, input).await?;
            if let Some(content_type) = output.content_type()
                && !accept_header_allows(&headers, content_type)
            {
                return Err(DaemonHandlerFailure::ResponseMismatch);
            }
            Ok(output.into_response()?.map(|body| body.on_finish(move || drop(permit))))
        })
        .await
}

/// Reads what the contract declares of a request, as its runtime does before the operation runs:
/// the path's parameters, the query items, the headers and the body. A request that does not read
/// as the operation's input is a mismatch.
async fn read_input(
    operation: &'static ContractOperation,
    parameters: &[(&'static str, String)],
    query: Option<&str>,
    headers: &HeaderMap,
    body: RequestBody,
) -> Result<OperationInput, DaemonHandlerFailure> {
    let path = parameters.iter().map(|(name, raw)| ((*name).to_owned(), unescape(raw))).collect();
    let query = read_query(operation.query, query)?;
    if !accept_header_is_well_formed(headers) {
        return Err(DaemonHandlerFailure::RequestMismatch);
    }
    if operation.confirms
        && let Some(confirm) = header_value(headers, DaemonWireHeaders::CONFIRM)
        && !matches!(unescape(&confirm).as_str(), "true" | "false")
    {
        return Err(DaemonHandlerFailure::RequestMismatch);
    }
    let body = match operation.request_body {
        None => Vec::new(),
        Some(request_body) => {
            let received =
                header_value(headers, header::CONTENT_TYPE.as_str()).and_then(|text| MediaType::parse(&text));
            if !request_body.content_types.iter().any(|option| content_type_matches(received.as_ref(), option)) {
                return Err(DaemonHandlerFailure::RequestMismatch);
            }
            match body {
                RequestBody::Read(body) => body,
                RequestBody::Arriving(body) => {
                    collect_body(body, usize::MAX).await.map_err(|_| DaemonHandlerFailure::RequestMismatch)?
                }
            }
        }
    };
    Ok(OperationInput { path, query, body })
}

/// The query items an operation declares, each read as the contract's runtime reads it. A required
/// item is the first `name=value` with its name: an item before it that is not `name=value`, or no
/// such item at all, is a mismatch. An optional item reads the whole query, where every item must
/// be `name=value`, and is the first with its name.
fn read_query(
    items: &[ContractQueryItem],
    query: Option<&str>,
) -> Result<HashMap<String, String>, DaemonHandlerFailure> {
    let mut found = HashMap::new();
    let query = query.filter(|query| !query.is_empty());
    for item in items {
        let value = match query {
            None => None,
            Some(query) => {
                let mut rest = query;
                let mut first = None;
                while !rest.is_empty() {
                    let (name, value) = next_query_item(&mut rest)?;
                    if name == item.name && first.is_none() {
                        first = Some(unescape(value));
                        if item.required {
                            break;
                        }
                    }
                }
                first
            }
        };
        match value {
            Some(value) => {
                found.insert(item.name.to_owned(), value);
            }
            None if item.required => return Err(DaemonHandlerFailure::RequestMismatch),
            None => {}
        }
    }
    Ok(found)
}

/// Takes the next `name=value` item off the front of `rest`: its unescaped name and its raw value.
/// An item with no `=` before the next `&` is a mismatch.
fn next_query_item<'a>(rest: &mut &'a str) -> Result<(String, &'a str), DaemonHandlerFailure> {
    let text = *rest;
    let Some(index) = text.find(['=', '&']).filter(|index| text.as_bytes()[*index] == b'=') else {
        return Err(DaemonHandlerFailure::RequestMismatch);
    };
    let name = unescape(&text[..index]);
    let after = &text[index + 1..];
    let (value, next) = match after.find('&') {
        Some(end) => (&after[..end], &after[end + 1..]),
        None => (after, ""),
    };
    *rest = next;
    Ok((name, value))
}

/// Percent-decoded text; text that does not decode reads as empty.
fn unescape(text: &str) -> String {
    let hex = |byte: Option<&u8>| {
        byte.and_then(|byte| char::from(*byte).to_digit(16)).and_then(|digit| u8::try_from(digit).ok())
    };
    let bytes = text.as_bytes();
    let mut decoded = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index] != b'%' {
            decoded.push(bytes[index]);
            index += 1;
            continue;
        }
        let (Some(high), Some(low)) = (hex(bytes.get(index + 1)), hex(bytes.get(index + 2))) else {
            return String::new();
        };
        decoded.push((high << 4) | low);
        index += 3;
    }
    String::from_utf8(decoded).unwrap_or_default()
}

/// Whether a body of the received type reads as `option`: no type, a malformed one or a wildcard
/// takes the first option; otherwise type and subtype must be the same.
fn content_type_matches(received: Option<&MediaType>, option: &str) -> bool {
    match received.map(|received| &received.kind) {
        None | Some(MediaKind::Any | MediaKind::AnySubtype(_)) => true,
        Some(MediaKind::Concrete(kind, subtype)) => MediaType::parse(option).is_some_and(|option| match option.kind {
            MediaKind::Any => true,
            MediaKind::AnySubtype(expected) => expected.eq_ignore_ascii_case(kind),
            MediaKind::Concrete(expected, expected_subtype) => {
                expected.eq_ignore_ascii_case(kind) && expected_subtype.eq_ignore_ascii_case(subtype)
            }
        }),
    }
}

/// Why a request's body was not read whole.
enum BodyFailure {
    TooLarge,
    Transport,
}

/// The whole body of a request, of at most `limit` bytes.
async fn collect_body(mut body: Incoming, limit: usize) -> Result<Vec<u8>, BodyFailure> {
    let mut data = Vec::new();
    while let Some(frame) = std::future::poll_fn(|context| Pin::new(&mut body).poll_frame(context)).await {
        if let Ok(chunk) = frame.map_err(|_| BodyFailure::Transport)?.into_data() {
            if chunk.len() > limit - data.len() {
                return Err(BodyFailure::TooLarge);
            }
            data.extend_from_slice(&chunk);
        }
    }
    Ok(data)
}

/// Runs the operation inside the request's context and maps what it answers.
async fn answer(
    shared: &ServerShared,
    operation: &'static ContractOperation,
    headers: &HeaderMap,
    input: OperationInput,
) -> Result<OperationOutput, DaemonHandlerFailure> {
    let context = match request_context(shared, headers) {
        Ok(context) => context,
        Err(error) => return Ok(error_output(shared, &error, None)),
    };
    let request = OperationRequest {
        path: input.path,
        query: input.query,
        body: input.body,
        correlation_id: context.correlation_id.clone(),
        protocol_version: context.protocol_version,
        client_name: DaemonWireRequestContext::client_name(),
        through_remote: DaemonRemoteRequest::caller().is_some(),
    };
    let Some(work) = shared.operations.serve(operation.operation_id, request) else {
        return Ok(error_output(shared, &not_served_error(operation.operation_id), Some(&context)));
    };
    match work.await {
        Ok(OperationReply { status, headers, mut body }) => {
            if operation.operation_id == "listDevices"
                && let Some(remote) = &shared.remote
                && let Some(caller) = DaemonRemoteRequest::caller()
                && let Some(view) = MobileDeviceList::new(&caller, remote.mobile_device.clone())
                && let OperationBody::Json(value) = &mut body
            {
                let mut list =
                    serde_json::from_value(value.take()).map_err(|_| DaemonHandlerFailure::ResponseMismatch)?;
                view.filter(&mut list).await;
                *value = serde_json::to_value(list).map_err(|_| DaemonHandlerFailure::ResponseMismatch)?;
            }
            Ok(OperationOutput::Reply { status, headers, body, protocol_version: context.protocol_version })
        }
        Err(OperationFailure::Trail(error)) => Ok(error_output(shared, &error, Some(&context))),
        Err(OperationFailure::RequestMismatch) => Err(DaemonHandlerFailure::RequestMismatch),
        Err(OperationFailure::ResponseMismatch) => Err(DaemonHandlerFailure::ResponseMismatch),
    }
}

fn request_context(shared: &ServerShared, headers: &HeaderMap) -> TrailResult<RequestContext> {
    let protocol_version = match DaemonWireRequestContext::selected_protocol_version() {
        Some(negotiated) => negotiated,
        None => DaemonWireProtocol::negotiate(
            header_value(headers, DaemonWireHeaders::PROTOCOL_VERSION).as_deref(),
            &DaemonWireProtocol::LOCAL_VERSIONS,
        )?,
    };
    let correlation_id = DaemonWireRequestContext::correlation_id()
        .unwrap_or_else(|| shared.correlation_generator.make_correlation_id());
    Ok(RequestContext { correlation_id, protocol_version })
}

/// A handler's failure as the contract's error response.
fn error_output(shared: &ServerShared, error: &TrailError, context: Option<&RequestContext>) -> OperationOutput {
    let correlation_id = context
        .map(|context| context.correlation_id.clone())
        .or_else(DaemonWireRequestContext::correlation_id)
        .unwrap_or_else(|| shared.correlation_generator.make_correlation_id());
    let protocol_version = context.map_or(ProtocolVersion::CURRENT, |context| context.protocol_version);
    let mapped = trail_wire::wire_error(error, &correlation_id);
    let status = StatusCode::from_u16(mapped.status_code).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
    let body = wire_json_pretty(&mapped.envelope).unwrap_or_default();
    OperationOutput::Failure { status, body, protocol_version }
}

/// Prepare the accepted response before closing admission. Only that response can release the
/// listener's barrier, including when a disconnected client leaves the server to drop it.
fn shutdown_daemon(
    shared: &ServerShared,
    context: &RequestContext,
    only_if_idle: bool,
) -> Result<DaemonWireResponse, DaemonHandlerFailure> {
    if shared.remote.is_some() {
        return Err(TrailError::new(TrailErrorCode::Forbidden, "Only a local client can stop Trail.").into());
    }
    let body =
        trail_wire::shutdown(shared.application.daemon_boot_id(), &context.correlation_id, context.protocol_version);
    let response = OperationOutput::Reply {
        status: 202,
        headers: ResponseHeaders::new(),
        body: OperationBody::Json(serde_json::to_value(&body).map_err(|_| DaemonHandlerFailure::ResponseMismatch)?),
        protocol_version: context.protocol_version,
    }
    .into_response()?;
    let task = if only_if_idle { shared.application.retire_if_idle()? } else { shared.application.begin_shutdown() };
    let barrier = shared.barrier.clone();
    barrier.register(task);
    Ok(response.map(|body| body.on_finish(move || barrier.response_did_finish())))
}

/// The parts of an `Accept` header: comma separated, empty parts skipped, spaces trimmed.
fn accept_parts(headers: &HeaderMap) -> Option<Vec<String>> {
    let accept = header_value(headers, header::ACCEPT.as_str())?;
    Some(accept.split(',').filter(|part| !part.is_empty()).map(|part| part.trim().to_owned()).collect())
}

/// Every type the request accepts reads as a media type with a valid quality.
fn accept_header_is_well_formed(headers: &HeaderMap) -> bool {
    let Some(parts) = accept_parts(headers) else { return true };
    parts.iter().all(|part| {
        let Some(media_type) = MediaType::parse(part) else { return false };
        match media_type.parameters.iter().find(|(name, _)| name == "q") {
            None => true,
            Some((_, quality)) => quality.parse::<f64>().is_ok_and(|quality| (0.0..=1.0).contains(&quality)),
        }
    })
}

/// Whether the request accepts a response of `content_type`.
fn accept_header_allows(headers: &HeaderMap, content_type: &str) -> bool {
    let Some(accept) = header_value(headers, header::ACCEPT.as_str()) else { return true };
    let values: Vec<String> = accept
        .split(',')
        .filter(|part| !part.is_empty())
        .filter_map(|part| part.split(';').find(|piece| !piece.is_empty()).map(|piece| piece.trim().to_lowercase()))
        .collect();
    if values.is_empty() {
        return true;
    }
    let Some(offered) = MediaType::parse(content_type) else { return false };
    values.iter().any(|value| {
        value == content_type || MediaType::parse(value).is_some_and(|accepted| offered.satisfies(&accepted))
    })
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum MediaKind {
    Any,
    AnySubtype(String),
    Concrete(String, String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct MediaType {
    kind: MediaKind,
    parameters: Vec<(String, String)>,
}

impl MediaType {
    /// `type/subtype` with `;name=value` parameters; a malformed parameter is skipped and of two
    /// with one name the first counts.
    fn parse(text: &str) -> Option<Self> {
        let mut components = text.split(';').filter(|part| !part.is_empty()).map(str::trim);
        let first = components.next()?;
        let parts: Vec<&str> = first.split('/').filter(|part| !part.is_empty()).collect();
        let kind = match parts.as_slice() {
            ["*", "*"] => MediaKind::Any,
            ["*", _] => return None,
            [kind, "*"] => MediaKind::AnySubtype((*kind).to_owned()),
            [kind, subtype] => MediaKind::Concrete((*kind).to_owned(), (*subtype).to_owned()),
            _ => return None,
        };
        let mut parameters: Vec<(String, String)> = Vec::new();
        for component in components {
            let pieces: Vec<&str> = component.split('=').filter(|piece| !piece.is_empty()).collect();
            if let [name, value] = pieces.as_slice()
                && !parameters.iter().any(|(existing, _)| existing == name)
            {
                parameters.push(((*name).to_owned(), (*value).to_owned()));
            }
        }
        Some(Self { kind, parameters })
    }

    /// Whether a response of this type satisfies an accepted type.
    fn satisfies(&self, accepted: &Self) -> bool {
        match (&accepted.kind, &self.kind) {
            (MediaKind::Concrete(..), MediaKind::Any | MediaKind::AnySubtype(_))
            | (MediaKind::AnySubtype(_), MediaKind::Any) => false,
            (MediaKind::Any, _) => true,
            (MediaKind::AnySubtype(accepted), MediaKind::AnySubtype(offered) | MediaKind::Concrete(offered, _)) => {
                accepted.eq_ignore_ascii_case(offered)
            }
            (
                MediaKind::Concrete(accepted_type, accepted_subtype),
                MediaKind::Concrete(offered_type, offered_subtype),
            ) => {
                accepted_type.eq_ignore_ascii_case(offered_type)
                    && accepted_subtype.eq_ignore_ascii_case(offered_subtype)
            }
        }
    }
}

/// Answers the WebSocket handshake of a connection's first request: `101` for a channel the guard
/// lets through, `400` for any other target or a refusal.
async fn upgrade(
    shared: &Arc<ServerShared>,
    peer: Option<Arc<RemotePeer>>,
    caller: Option<DaemonRemoteRequestCaller>,
    key: &str,
    mut request: Request<Incoming>,
) -> DaemonWireResponse {
    let channel = DaemonWebSocketChannel::resolve(request.uri().path()).filter(|_| request.method() == Method::GET);
    let Some(channel) = channel else { return failed_upgrade() };
    let authorized = shared.request_guard.authorize_request(request.headers(), None, request.uri().path());
    let selected = match authorized.and_then(|selected| {
        channel.validate(selected)?;
        Ok(selected)
    }) {
        Ok(selected) => selected,
        Err(_) => {
            WEB_SOCKET_LOG.debug(channel.rejection_message(), &[("error.type", LogValue::public("TrailError"))]);
            return failed_upgrade();
        }
    };
    // A passive observation channel can reconnect. All other channels may hold a device or drive
    // it, so protect them from the handshake through the last message.
    let permit = match shared.application.admit_work() {
        Ok(permit) => (channel != DaemonWebSocketChannel::Observations).then_some(permit),
        Err(error) => {
            WEB_SOCKET_LOG.debug(channel.rejection_message(), &[("error.type", LogValue::error_type(&error))]);
            return failed_upgrade();
        }
    };
    let client_name = DaemonWireHeaders::client_name_of(request.headers());
    let through_remote = caller.is_some();
    let upgrading = hyper::upgrade::on(&mut request);
    let tracked =
        RemoteConnectionRegistry::track(shared.remote.as_ref().map(|remote| &remote.connections), caller.as_ref());
    let (connection, revocation) = ending_with(shared, tracked);
    // The connection's place, its count and its client's revocation, until the channel ends.
    let open = (shared.connection_guard(), peer, revocation, permit);
    match channel {
        DaemonWebSocketChannel::Observations => {
            tokio::spawn(async move {
                let _open = open;
                match upgrading.await {
                    Ok(upgraded) => {
                        run_observation_connection(connection, TokioIo::new(upgraded), selected, caller).await
                    }
                    Err(error) => WEB_SOCKET_LOG.debug(
                        "Observation channel WebSocket transport failed",
                        &[("error.type", LogValue::error_type(&error))],
                    ),
                }
            });
        }
        DaemonWebSocketChannel::SessionHolds => {
            tokio::spawn(async move {
                let _open = open;
                match upgrading.await {
                    Ok(upgraded) => {
                        run_session_hold_connection(connection, TokioIo::new(upgraded), selected, client_name).await;
                    }
                    Err(error) => WEB_SOCKET_LOG.debug(
                        "WebSocket Session hold transport ended with an error",
                        &[("error.type", LogValue::error_type(&error))],
                    ),
                }
            });
        }
        DaemonWebSocketChannel::ScreenStreams => {
            tokio::spawn(async move {
                let _open = open;
                match upgrading.await {
                    Ok(upgraded) => {
                        let stream = TokioIo::new(upgraded);
                        run_screen_stream_connection(connection, stream, selected, client_name, through_remote).await;
                    }
                    Err(error) => WEB_SOCKET_LOG.debug(
                        "Screen stream WebSocket transport ended with an error",
                        &[("error.type", LogValue::error_type(&error))],
                    ),
                }
            });
        }
        DaemonWebSocketChannel::LogFollows => {
            tokio::spawn(async move {
                let _open = open;
                match upgrading.await {
                    Ok(upgraded) => {
                        run_log_follow_connection(connection, TokioIo::new(upgraded), selected, client_name).await;
                    }
                    Err(error) => WEB_SOCKET_LOG.debug(
                        "Log follow WebSocket transport ended with an error",
                        &[("error.type", LogValue::error_type(&error))],
                    ),
                }
            });
        }
        DaemonWebSocketChannel::NetworkEvents => {
            tokio::spawn(async move {
                let _open = open;
                match upgrading.await {
                    Ok(upgraded) => {
                        run_network_event_connection(connection, TokioIo::new(upgraded), selected, client_name).await;
                    }
                    Err(error) => WEB_SOCKET_LOG.debug(
                        "Network event WebSocket transport ended with an error",
                        &[("error.type", LogValue::error_type(&error))],
                    ),
                }
            });
        }
    }
    let mut response = Response::new(DaemonWireBody::empty());
    *response.status_mut() = StatusCode::SWITCHING_PROTOCOLS;
    let headers = response.headers_mut();
    headers.insert(DaemonWireHeaders::PROTOCOL_VERSION, protocol_header(selected));
    headers.insert(header::UPGRADE, HeaderValue::from_static("websocket"));
    if let Ok(accept) = HeaderValue::from_str(&derive_accept_key(key.as_bytes())) {
        headers.insert(header::SEC_WEBSOCKET_ACCEPT, accept);
    }
    headers.insert(header::CONNECTION, HeaderValue::from_static("upgrade"));
    response
}

/// What serves a WebSocket: `shared`, also ending when the paired client it belongs to is revoked.
/// The task that watches for that lives with the connection.
fn ending_with(
    shared: &Arc<ServerShared>,
    tracked: Option<RemoteConnectionRegistration>,
) -> (Arc<ServerShared>, Option<OwnedTask<()>>) {
    let Some(mut tracked) = tracked else { return (shared.clone(), None) };
    let (end, stopping) = watch::channel(false);
    let mut listener_stopping = shared.listener_stopping.clone();
    let watching = OwnedTask::spawn(async move {
        tokio::select! {
            () = until_stopping(&mut listener_stopping) => {}
            () = tracked.ended() => {}
        }
        end.send_replace(true);
        // The sender stays until the connection is done with it.
        std::future::pending::<()>().await;
    });
    (Arc::new(ServerShared { stopping, ..ServerShared::clone(shared) }), Some(watching))
}

/// How an observation connection's handler ended.
enum ObservationEnding {
    /// The client closed, or the connection ended between messages.
    ClientLeft,
    ReaderFailed(WebSocketError),
    /// The outbound queue ended, and reading stopped with it.
    WriterFinished,
    WriterFailed(WebSocketError),
    Stopped,
}

/// One `/v0/observations` connection: `observe.welcome` first, then the client's messages are read
/// while the connection's single outbound queue is written.
async fn run_observation_connection<S>(
    shared: Arc<ServerShared>,
    stream: S,
    selected: ProtocolVersion,
    caller: Option<DaemonRemoteRequestCaller>,
) where
    S: AsyncRead + AsyncWrite + Send + 'static,
{
    let connection_id = format!("observations-ws-{}", uuid::Uuid::new_v4());
    let limit = shared.maximum_web_socket_message_bytes;
    let mut socket = DaemonWebSocket::new(stream, limit);
    let resolver_application = shared.application.clone();
    let through_remote = caller.is_some();
    let mut options = DaemonObservationChannelWireSessionOptions::new(
        shared.observation_channel.clone(),
        selected,
        limit,
        connection_id.clone(),
        Arc::new(move |selector: String| {
            let application = resolver_application.clone();
            Box::pin(async move {
                if let Ok(canonical) = DeviceId::parse(&selector) {
                    canonical.check_access(through_remote)?;
                    return Ok(canonical);
                }
                application.resolve_device_selector(&selector, DeviceSelectionScope::Started).await
            })
        }),
        WEB_SOCKET_LOG,
    );
    // Through the remote listener and the web mirror the daemon names the client itself. The page is
    // a person's mirror on this computer, as Trail Desktop is.
    options.forced_client_kind = if shared.web_mirror.is_some() {
        Some(SessionClientKind::Desktop)
    } else {
        caller.is_some().then_some(SessionClientKind::Remote)
    }
    .map(|kind| kind.as_str().to_owned());
    if let (Some(remote), Some(caller)) = (&shared.remote, caller) {
        options.mobile_devices = MobileDeviceList::new(&caller, remote.mobile_device.clone());
    }
    let session = match DaemonObservationChannelWireSession::new(options) {
        Ok(session) => session,
        Err(_) => {
            WEB_SOCKET_LOG.debug(
                "Observation channel WebSocket transport failed",
                &[("connection", LogValue::id(&connection_id)), ("error.type", LogValue::public("TrailError"))],
            );
            close_web_socket(socket, &shared, NORMAL_CLOSURE, true).await;
            return;
        }
    };
    session.start();
    let outbox = session.outbox();
    let mut stopping = shared.stopping.clone();
    let ending = {
        let reader = &mut socket.reader;
        let writer = &socket.writer;
        let reading = async {
            while let Some(message) = reader.next_message().await? {
                match message {
                    WebSocketMessage::Text(text) => session.receive_text(&text),
                    WebSocketMessage::Binary(_) => session.receive_binary(),
                }
            }
            session.disconnect();
            Ok::<(), WebSocketError>(())
        };
        let writing = async {
            while let Some(message) = outbox.next().await {
                writer.send_text(&message.text).await?;
                if message.terminal {
                    break;
                }
            }
            Ok::<(), WebSocketError>(())
        };
        tokio::select! {
            read = reading => read.map_or_else(ObservationEnding::ReaderFailed, |()| ObservationEnding::ClientLeft),
            written = writing => written.map_or_else(ObservationEnding::WriterFailed, |()| ObservationEnding::WriterFinished),
            () = until_stopping(&mut stopping) => ObservationEnding::Stopped,
        }
    };
    session.disconnect();
    let connection = ("connection", LogValue::id(&connection_id));
    let reading_stopped = match ending {
        ObservationEnding::ClientLeft => false,
        ObservationEnding::WriterFinished | ObservationEnding::Stopped => {
            WEB_SOCKET_LOG.debug("Observation channel WebSocket handler was cancelled", &[connection]);
            true
        }
        ObservationEnding::ReaderFailed(error) => {
            WEB_SOCKET_LOG.debug(
                "Observation channel WebSocket transport failed",
                &[connection, ("error.type", LogValue::public(error.type_name()))],
            );
            false
        }
        ObservationEnding::WriterFailed(error) => {
            WEB_SOCKET_LOG.debug(
                "Observation channel WebSocket transport failed",
                &[connection, ("error.type", LogValue::public(error.type_name()))],
            );
            true
        }
    };
    // Once reading has stopped, the client's close is not awaited.
    close_web_socket(socket, &shared, NORMAL_CLOSURE, !reading_stopped).await;
}

/// One `/v0/session-holds` connection: at most one Session, held while the connection lives.
async fn run_session_hold_connection<S>(
    shared: Arc<ServerShared>,
    stream: S,
    selected: ProtocolVersion,
    client_name: Option<String>,
) where
    S: AsyncRead + AsyncWrite + Send + 'static,
{
    let connection_id = format!("ws-{}", uuid::Uuid::new_v4());
    let limit = shared.maximum_web_socket_message_bytes;
    let socket = DaemonWebSocket::new(stream, limit);
    let channel = DaemonWebSocketChannel::SessionHolds;
    let Some(mut socket) = own_channel(socket, channel, &shared, client_name.as_deref(), false).await else { return };
    let wire = DaemonSessionHoldWireSession::new(DaemonSessionHoldWireSessionOptions {
        application: shared.application.clone(),
        connection_id: connection_id.clone(),
        selected_version: selected,
        client_name,
        through_remote: false,
        maximum_message_bytes: limit,
        logger: WEB_SOCKET_LOG,
    });
    match wire {
        Ok(wire) => {
            let mut stopping = shared.stopping.clone();
            serve_session_hold(&mut socket, &wire, &connection_id, &mut stopping, WEB_SOCKET_LOG).await;
        }
        Err(_) => WEB_SOCKET_LOG.debug(
            "WebSocket Session hold initialization failed",
            &[("connection", LogValue::id(&connection_id)), ("error.type", LogValue::public("TrailError"))],
        ),
    }
    close_web_socket(socket, &shared, NORMAL_CLOSURE, true).await;
}

/// `/v0/log-follows` on one connection: the client's messages and the follow's events, until the
/// follow ends, the client leaves or the listener stops.
async fn run_log_follow_connection<S>(
    shared: Arc<ServerShared>,
    stream: S,
    selected: ProtocolVersion,
    client_name: Option<String>,
) where
    S: AsyncRead + AsyncWrite + Send + 'static,
{
    let connection_id = format!("logs-ws-{}", uuid::Uuid::new_v4());
    let limit = shared.maximum_web_socket_message_bytes;
    let socket = DaemonWebSocket::new(stream, limit);
    let channel = DaemonWebSocketChannel::LogFollows;
    let Some(mut socket) = own_channel(socket, channel, &shared, client_name.as_deref(), false).await else { return };
    let wire = DaemonLogFollowWireSession::new(DaemonLogFollowWireSessionOptions {
        application: shared.application.clone(),
        connection_id: connection_id.clone(),
        selected_version: selected,
        client_name,
        maximum_message_bytes: limit,
        logger: WEB_SOCKET_LOG,
    });
    let (wire, outbound) = match wire.map(|wire| {
        let outbound = wire.take_outbound();
        (wire, outbound)
    }) {
        Ok((wire, Some(outbound))) => (wire, outbound),
        Ok((_, None)) | Err(_) => {
            WEB_SOCKET_LOG.debug(
                "Log follow WebSocket initialization failed",
                &[("connection", LogValue::id(&connection_id)), ("error.type", LogValue::public("TrailError"))],
            );
            close_web_socket(socket, &shared, NORMAL_CLOSURE, true).await;
            return;
        }
    };
    let mut stopping = shared.stopping.clone();
    let ending = serve_log_follow(&mut socket, &wire, outbound, &connection_id, &mut stopping, WEB_SOCKET_LOG).await;
    // Once the listener stops, nothing more goes out.
    if let Some(await_client) = ending {
        close_web_socket(socket, &shared, NORMAL_CLOSURE, await_client).await;
    }
}

/// `/v0/network-events` on one connection: the client's messages and the stream's events, until
/// the stream ends, the client leaves or the listener stops.
async fn run_network_event_connection<S>(
    shared: Arc<ServerShared>,
    stream: S,
    selected: ProtocolVersion,
    client_name: Option<String>,
) where
    S: AsyncRead + AsyncWrite + Send + 'static,
{
    let connection_id = format!("network-ws-{}", uuid::Uuid::new_v4());
    let limit = shared.maximum_web_socket_message_bytes;
    let socket = DaemonWebSocket::new(stream, limit);
    let channel = DaemonWebSocketChannel::NetworkEvents;
    let Some(mut socket) = own_channel(socket, channel, &shared, client_name.as_deref(), false).await else { return };
    let wire = DaemonNetworkEventWireSession::new(DaemonNetworkEventWireSessionOptions {
        application: shared.application.clone(),
        connection_id: connection_id.clone(),
        selected_version: selected,
        client_name,
        maximum_message_bytes: limit,
        logger: WEB_SOCKET_LOG,
    });
    let Ok(wire) = wire else {
        WEB_SOCKET_LOG.debug(
            "Network event WebSocket transport ended with an error",
            &[("connection", LogValue::id(&connection_id)), ("error.type", LogValue::public("TrailError"))],
        );
        close_web_socket(socket, &shared, NORMAL_CLOSURE, true).await;
        return;
    };
    let mut stopping = shared.stopping.clone();
    let ending = serve_network_events(&mut socket, &wire, &connection_id, &mut stopping, WEB_SOCKET_LOG).await;
    // Once the listener stops, nothing more goes out.
    if let Some(await_client) = ending {
        close_web_socket(socket, &shared, NORMAL_CLOSURE, await_client).await;
    }
}

/// `/v0/screen-streams` on one connection: the stream's controls, media and touches through one
/// ordered writer, until the stream ends, the client leaves or the listener stops.
async fn run_screen_stream_connection<S>(
    shared: Arc<ServerShared>,
    stream: S,
    selected: ProtocolVersion,
    client_name: Option<String>,
    through_remote: bool,
) where
    S: AsyncRead + AsyncWrite + Send + 'static,
{
    let connection_id = format!("stream-ws-{}", uuid::Uuid::new_v4());
    let limit = shared.maximum_web_socket_message_bytes;
    let socket = DaemonWebSocket::new(stream, limit);
    let channel = DaemonWebSocketChannel::ScreenStreams;
    let Some(mut socket) = own_channel(socket, channel, &shared, client_name.as_deref(), through_remote).await else {
        return;
    };
    let clock = shared.application.stream_clock().clone();
    let mailbox = Arc::new(DaemonScreenStreamOutboundMailbox::new(
        1,
        ScreenStreamLimits::MAXIMUM_MAILBOX_BYTES,
        Some(2 * (ScreenStreamLimits::MAXIMUM_PAYLOAD_BYTES + ScreenStreamWireCodec::HEADER_LENGTH)),
        |message: &DaemonScreenStreamOutbound| match message {
            DaemonScreenStreamOutbound::Text { text, .. } => text.len(),
            DaemonScreenStreamOutbound::Binary(segments) => segments.byte_count(),
            DaemonScreenStreamOutbound::BinarySynchronizationPoint { configuration, keyframe } => {
                configuration.byte_count().saturating_add(keyframe.byte_count())
            }
        },
        |message: &DaemonScreenStreamOutbound| match message {
            DaemonScreenStreamOutbound::Text { .. } => 0,
            DaemonScreenStreamOutbound::Binary(_) => 1,
            DaemonScreenStreamOutbound::BinarySynchronizationPoint { .. } => 2,
        },
        DaemonScreenStreamOutboundMailbox::<DaemonScreenStreamOutbound>::DEFAULT_MAXIMUM_WAITING_SENDERS,
        clock.clone(),
    ));
    let statistics = mailbox.clone();
    let mut options =
        DaemonScreenStreamWireSessionOptions::new(shared.application.clone(), connection_id.clone(), selected);
    options.client_name = client_name;
    options.through_remote = through_remote;
    options.maximum_message_bytes = limit;
    options.logger = WEB_SOCKET_LOG;
    options.clock = clock;
    options.transport_statistics = Arc::new(move || statistics.statistics_snapshot());
    let wire = match DaemonScreenStreamWireSession::new(options) {
        Ok(wire) => Arc::new(wire),
        Err(_) => {
            WEB_SOCKET_LOG.debug(
                "Screen stream WebSocket initialization failed",
                &[("connection", LogValue::id(&connection_id)), ("error.type", LogValue::public("TrailError"))],
            );
            close_web_socket(socket, &shared, NORMAL_CLOSURE, true).await;
            return;
        }
    };
    let sequencer = DaemonScreenStreamOutboundSequencer::new(mailbox.clone(), |_| {});
    let mut stopping = shared.stopping.clone();
    let ending =
        serve_screen_stream(&mut socket, &wire, &mailbox, &sequencer, &connection_id, &mut stopping, WEB_SOCKET_LOG)
            .await;
    match ending {
        ScreenStreamEnding::Finished { reader_stopped } => {
            close_web_socket(socket, &shared, NORMAL_CLOSURE, !reader_stopped).await;
        }
        ScreenStreamEnding::Failed { failure, reader_stopped } => {
            WEB_SOCKET_LOG.debug(
                "Screen stream WebSocket transport ended with an error",
                &[("connection", LogValue::id(&connection_id)), ("error.type", LogValue::public(failure.type_name()))],
            );
            close_web_socket(socket, &shared, failure.close_code(), !reader_stopped).await;
        }
        // Once the listener stops, nothing more goes out; a revoked client gets its close.
        ScreenStreamEnding::Stopped => close_web_socket(socket, &shared, NORMAL_CLOSURE, false).await,
    }
}

/// The socket when this process serves the channel. One about a device another process drives is
/// served to its end here.
async fn own_channel<S>(
    mut socket: DaemonWebSocket<S>,
    channel: DaemonWebSocketChannel,
    shared: &ServerShared,
    client_name: Option<&str>,
    through_remote: bool,
) -> Option<DaemonWebSocket<S>>
where
    S: AsyncRead + AsyncWrite + Send + 'static,
{
    let Some(channels) = shared.operations.foreign_channels() else { return Some(socket) };
    let mut stopping = shared.stopping.clone();
    let owner = serve_foreign_channel(
        &mut socket,
        channel,
        &*channels,
        client_name,
        through_remote,
        &mut stopping,
        WEB_SOCKET_LOG,
    )
    .await;
    match owner {
        ChannelOwner::Own => Some(socket),
        ChannelOwner::Foreign(code) => {
            close_web_socket(socket, shared, code, true).await;
            None
        }
    }
}

/// Ends a channel's socket once its handler is done: a close with `code` unless a close already
/// went out or came in, then, when `await_client` holds, up to the close timeout for the client's
/// own close. Once the listener is stopping nothing more is written and nothing awaited; the socket
/// just closes.
async fn close_web_socket<S>(mut socket: DaemonWebSocket<S>, shared: &ServerShared, code: u16, await_client: bool)
where
    S: AsyncRead + AsyncWrite + Send + 'static,
{
    let mut stopping = shared.listener_stopping.clone();
    let closed = tokio::select! {
        biased;
        () = until_stopping(&mut stopping) => return,
        closed = socket.writer.close(code) => closed,
    };
    if !await_client || closed.is_err() || socket.writer.phase() != ClosePhase::Closing {
        return;
    }
    tokio::select! {
        () = until_stopping(&mut stopping) => {}
        () = socket.reader.finish_closing() => {}
        () = shared.clock.sleep_for(WEB_SOCKET_CLOSE_TIMEOUT) => {}
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use futures_util::future::BoxFuture;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::sync::{Notify, oneshot};
    use trail_base::{ContinuousRuntimeClock, OnDrop};
    use trail_daemon_application::DaemonApplicationConfiguration;
    use trail_daemon_operations::OperationResult;
    use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
    use trail_runtime::SessionCallConfirmation;

    use super::*;
    use crate::boot::DaemonComposition;
    use crate::infrastructure::DaemonBearerToken;

    /// How one probed operation ended: `Some(true)` when it ran to its end, `Some(false)` when it
    /// was dropped.
    #[derive(Default)]
    struct Probe {
        started: Notify,
        release: Notify,
        finished: Mutex<Option<bool>>,
        ended: Notify,
    }

    impl Probe {
        fn end(&self, completed: bool) {
            *self.finished.lock().unwrap() = Some(completed);
            self.ended.notify_one();
        }

        fn run(probe: Arc<Self>, waits_forever: bool) -> BoxFuture<'static, OperationResult> {
            Box::pin(async move {
                let dropped = probe.clone();
                let guard = OnDrop::new(move || dropped.end(false));
                probe.started.notify_one();
                if waits_forever {
                    std::future::pending::<()>().await;
                }
                probe.release.notified().await;
                guard.disarm();
                probe.end(true);
                Ok(OperationReply::bytes("text/plain", ResponseHeaders::new(), b"done".to_vec()))
            })
        }
    }

    struct ProbeOperations {
        wait: Arc<Probe>,
        start: Arc<Probe>,
    }

    impl DaemonOperations for ProbeOperations {
        fn serve(&self, operation_id: &str, _request: OperationRequest) -> Option<BoxFuture<'static, OperationResult>> {
            match operation_id {
                "waitForSynchronization" => Some(Probe::run(self.wait.clone(), true)),
                "startDevice" => Some(Probe::run(self.start.clone(), false)),
                "getHealth" => Some(Box::pin(async {
                    tokio::task::yield_now().await;
                    let text = if SessionCallConfirmation::is_confirmed() { "confirmed" } else { "unconfirmed" };
                    Ok(OperationReply::bytes("text/plain", ResponseHeaders::new(), text.as_bytes().to_vec()))
                })),
                _ => None,
            }
        }
    }

    struct Probed {
        port: u16,
        token: String,
        _home: tempfile::TempDir,
        stop: Option<oneshot::Sender<()>>,
    }

    async fn serve_probes(operations: Arc<dyn DaemonOperations>) -> Probed {
        let home = tempfile::tempdir().unwrap();
        let clock = ContinuousRuntimeClock::shared();
        let runtime =
            DaemonRuntimeService::new(DaemonRuntimeServiceConfiguration::new("boot-probes", Vec::new())).unwrap();
        let mut configuration =
            DaemonApplicationConfiguration::new(runtime, home.path().to_path_buf(), home.path().join("device-frames"));
        configuration.stream_clock = clock.clone();
        let composition = DaemonComposition::assemble(configuration, Vec::new()).await;
        let token = DaemonBearerToken::generate().unwrap();
        let (listening, port) = oneshot::channel();
        let (stop, stopped) = oneshot::channel::<()>();
        let (termination, termination_requests) = mpsc::unbounded_channel();
        let options = DaemonHostTransportOptions {
            application: composition.application.clone(),
            operations,
            observation_channel: composition.observation_channel.clone(),
            token: token.clone(),
            port: 0,
            maximum_web_socket_message_bytes: 1_048_576,
            logger: LOG,
            clock,
            termination_requests: Some(termination_requests),
            on_listening: Box::new(move |port| {
                Box::pin(async move {
                    listening.send(port).unwrap();
                    Ok(())
                })
            }),
            on_shutdown_requested: Box::new(|| Box::pin(async {})),
        };
        tokio::spawn(async move {
            let _composition = composition;
            run_available_host_transport(options).await
        });
        tokio::spawn(async move {
            // Either the test asked for the stop or it ended without asking.
            let _ = stopped.await;
            let _ = termination.send(super::super::DaemonTerminationRequest { signal: "SIGTERM".to_owned() });
        });
        Probed { port: port.await.unwrap(), token: token.raw_value().to_owned(), _home: home, stop: Some(stop) }
    }

    fn post(probed: &Probed, path: &str) -> String {
        format!(
            "POST {path} HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nAuthorization: Bearer {}\r\nX-Trail-Protocol-Version: 0.12\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{{}}",
            probed.port, probed.token
        )
    }

    #[tokio::test]
    async fn a_wait_stops_when_its_caller_hangs_up_and_other_routes_keep_running() {
        let wait = Arc::new(Probe::default());
        let start = Arc::new(Probe::default());
        let mut probed = serve_probes(Arc::new(ProbeOperations { wait: wait.clone(), start: start.clone() })).await;

        let mut waiting = TcpStream::connect(("127.0.0.1", probed.port)).await.unwrap();
        waiting.write_all(post(&probed, "/v0/synchronization-waits").as_bytes()).await.unwrap();
        wait.started.notified().await;
        let mut starting = TcpStream::connect(("127.0.0.1", probed.port)).await.unwrap();
        starting.write_all(post(&probed, "/v0/device-starts").as_bytes()).await.unwrap();
        start.started.notified().await;

        drop(waiting);
        drop(starting);
        tokio::time::timeout(Duration::from_secs(10), wait.ended.notified()).await.unwrap();
        assert_eq!(*wait.finished.lock().unwrap(), Some(false));
        for _ in 0..10 {
            tokio::task::yield_now().await;
        }
        assert_eq!(*start.finished.lock().unwrap(), None);
        start.release.notify_one();
        tokio::time::timeout(Duration::from_secs(10), start.ended.notified()).await.unwrap();
        assert_eq!(*start.finished.lock().unwrap(), Some(true));
        drop(probed.stop.take());
    }

    #[tokio::test]
    async fn trail_confirm_true_reaches_the_handler_and_anything_else_does_not() {
        let probes = ProbeOperations { wait: Arc::default(), start: Arc::default() };
        let mut probed = serve_probes(Arc::new(probes)).await;
        for (header, expected) in [
            (Some("true"), "confirmed"),
            (None, "unconfirmed"),
            (Some("false"), "unconfirmed"),
            (Some("yes"), "unconfirmed"),
        ] {
            let extra = header.map(|value| format!("Trail-Confirm: {value}\r\n")).unwrap_or_default();
            let request = format!(
                "GET /v0/health HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nAuthorization: Bearer {}\r\nX-Trail-Protocol-Version: 0.12\r\n{extra}Connection: close\r\n\r\n",
                probed.port, probed.token
            );
            let mut stream = TcpStream::connect(("127.0.0.1", probed.port)).await.unwrap();
            stream.write_all(request.as_bytes()).await.unwrap();
            let mut response = String::new();
            stream.read_to_string(&mut response).await.unwrap();
            assert!(response.ends_with(&format!("\r\n\r\n{expected}")), "{header:?}: {response}");
        }
        drop(probed.stop.take());
    }

    #[test]
    fn the_web_socket_handshake_needs_one_key_and_version_thirteen() {
        let mut headers = HeaderMap::new();
        headers.insert(header::UPGRADE, HeaderValue::from_static("h2c, WebSocket"));
        headers.insert(header::SEC_WEBSOCKET_KEY, HeaderValue::from_static("dGhlIHNhbXBsZSBub25jZQ=="));
        headers.insert(header::SEC_WEBSOCKET_VERSION, HeaderValue::from_static("13"));
        assert_eq!(web_socket_key(&headers).as_deref(), Some("dGhlIHNhbXBsZSBub25jZQ=="));
        headers.insert(header::SEC_WEBSOCKET_VERSION, HeaderValue::from_static("8"));
        assert_eq!(web_socket_key(&headers), None);
        headers.insert(header::SEC_WEBSOCKET_VERSION, HeaderValue::from_static("13"));
        headers.insert(header::SEC_WEBSOCKET_KEY, HeaderValue::from_static("a, b"));
        assert_eq!(web_socket_key(&headers), None);
        headers.insert(header::SEC_WEBSOCKET_KEY, HeaderValue::from_static("a"));
        headers.insert(header::UPGRADE, HeaderValue::from_static("h2c"));
        assert_eq!(web_socket_key(&headers), None);
    }

    #[test]
    fn channels_are_found_by_their_path_with_empty_parts_ignored() {
        assert_eq!(DaemonWebSocketChannel::resolve("/v0/observations"), Some(DaemonWebSocketChannel::Observations));
        assert_eq!(DaemonWebSocketChannel::resolve("//v0/observations/"), Some(DaemonWebSocketChannel::Observations));
        assert_eq!(DaemonWebSocketChannel::resolve("/v0/Observations"), None);
        assert_eq!(DaemonWebSocketChannel::resolve("/v0/health"), None);
    }

    #[test]
    fn accept_headers_read_as_the_contract_runtime_reads_them() {
        let accept = |value: &str| {
            let mut headers = HeaderMap::new();
            headers.insert(header::ACCEPT, HeaderValue::from_str(value).unwrap());
            headers
        };
        assert!(accept_header_is_well_formed(&HeaderMap::new()));
        assert!(accept_header_is_well_formed(&accept("application/json,,text/html;q=0.2")));
        assert!(!accept_header_is_well_formed(&accept("text")));
        assert!(!accept_header_is_well_formed(&accept(" , ")));
        assert!(!accept_header_is_well_formed(&accept("text/html;q=x")));
        assert!(!accept_header_is_well_formed(&accept("*/json")));
        assert!(accept_header_allows(&accept("*/*"), "application/json"));
        assert!(accept_header_allows(&accept("APPLICATION/*"), "application/json"));
        assert!(accept_header_allows(&accept("text/html, application/json;q=0.1"), "application/json"));
        assert!(!accept_header_allows(&accept("text/html"), "application/json"));
        assert!(!accept_header_allows(&accept("application/xml"), "application/json"));
        assert!(accept_header_allows(&accept("image/*"), "image/png"));
    }

    #[test]
    fn a_body_reads_as_json_unless_it_names_another_type() {
        let parsed = |text: &str| MediaType::parse(text);
        assert!(content_type_matches(None, "application/json"));
        assert!(content_type_matches(parsed("application/json; charset=utf-8").as_ref(), "application/json"));
        assert!(content_type_matches(parsed("Application/JSON").as_ref(), "application/json"));
        assert!(content_type_matches(parsed("*/*").as_ref(), "application/json"));
        assert!(content_type_matches(parsed("text/*").as_ref(), "application/json"));
        assert!(!content_type_matches(parsed("text/plain").as_ref(), "application/json"));
        assert!(content_type_matches(parsed("application/json, text/plain").as_ref(), "application/json"));
    }

    #[test]
    fn query_items_read_as_the_contract_runtime_reads_them() {
        const PLATFORM: ContractQueryItem = ContractQueryItem { name: "platform", required: true };
        const APPROVER: ContractQueryItem = ContractQueryItem { name: "approver", required: false };
        let read = |items: &[ContractQueryItem], query: Option<&str>| read_query(items, query).ok();
        let one = |name: &str, value: &str| Some(HashMap::from([(name.to_owned(), value.to_owned())]));
        // A required item stops at its first `name=value`; what follows it is not read.
        assert_eq!(read(&[PLATFORM], Some("platform=ios&platform=android")), one("platform", "ios"));
        assert_eq!(read(&[PLATFORM], Some("other=1&platform=a%20b+c")), one("platform", "a b+c"));
        assert_eq!(read(&[PLATFORM], Some("platform=ios&flag")), one("platform", "ios"));
        assert_eq!(read(&[PLATFORM], Some("platform=ios&&x=1")), one("platform", "ios"));
        assert_eq!(read(&[PLATFORM], Some("flag&platform=ios")), None);
        assert_eq!(read(&[PLATFORM], Some("other=1")), None);
        assert_eq!(read(&[PLATFORM], Some("")), None);
        assert_eq!(read(&[PLATFORM], None), None);
        // An optional item reads the whole query.
        assert_eq!(read(&[APPROVER], Some("approver=true&flag")), None);
        assert_eq!(read(&[APPROVER], Some("approver=true&&x=1")), None);
        assert_eq!(read(&[APPROVER], Some("x=1&approver=false&approver=true")), one("approver", "false"));
        assert_eq!(read(&[APPROVER], Some("")), Some(HashMap::new()));
        assert_eq!(read(&[APPROVER], Some("other=1")), Some(HashMap::new()));
        assert_eq!(read(&[APPROVER], Some("approver=%ZZ")), one("approver", ""));
        assert_eq!(read(&[APPROVER], Some("approver=a=b")), one("approver", "a=b"));
        // An operation that declares no item does not read the query.
        assert_eq!(read(&[], Some("flag")), Some(HashMap::new()));
    }

    #[test]
    fn percent_encoding_decodes_or_reads_as_empty() {
        assert_eq!(unescape("apache%2D2.0"), "apache-2.0");
        assert_eq!(unescape("caf%C3%A9"), "café");
        assert_eq!(unescape("100%"), "");
        assert_eq!(unescape("%E9"), "");
        assert_eq!(unescape("a+b"), "a+b");
    }
}
