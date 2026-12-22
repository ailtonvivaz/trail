//! The daemon's HTTP/1.1 server on loopback: REST operations through the request guard, and
//! WebSocket upgrades for the channels. A request outside the contract answers `404` with an empty
//! body; an operation the daemon does not serve answers `503 capability_unavailable` after the
//! guard. Every response names the server `Trail`.

use std::collections::HashMap;
use std::convert::Infallible;
use std::net::Ipv4Addr;
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use hyper::body::{Body as _, Incoming};
use hyper::header::{self, HeaderMap, HeaderName, HeaderValue};
use hyper::server::conn::http1;
use hyper::service::service_fn;
use hyper::{Request, Response, StatusCode};
use hyper_util::rt::TokioIo;
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{mpsc, watch};
use tokio_tungstenite::WebSocketStream;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::handshake::derive_accept_key;
use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;
use tokio_tungstenite::tungstenite::protocol::{CloseFrame, Role, WebSocketConfig};
use trail_api::ProtocolVersion;
use trail_base::{DeviceId, OwnedTask, SharedClock, TrailError, TrailErrorCode, TrailResult, run_to_completion};
use trail_daemon_application::DaemonApplication;
use trail_daemon_operations::{OperationBody, OperationFailure, OperationReply, OperationRequest};
use trail_device::DeviceSelectionScope;
use trail_logging::{Area, LogValue, Logger};
use trail_wire::ResponseHeaders;

use super::{
    ContractOperation, ContractRouter, DaemonCallConfirmationMiddleware, DaemonCallerCancellationMiddleware,
    DaemonHostTransportOptions, DaemonOperations, DaemonShutdownResponseBarrier, DaemonShutdownResponseMiddleware,
    DaemonShutdownTask, DaemonTransportFailure, not_served_error,
};
use crate::observations::DaemonObservationChannelContext;
use crate::wire::{
    DaemonCorrelationIdGenerating, DaemonHandlerFailure, DaemonObservationChannelProtocol,
    DaemonObservationChannelWireSession, DaemonObservationChannelWireSessionOptions, DaemonRequestGuard,
    DaemonWireBody, DaemonWireHeaders, DaemonWireProtocol, DaemonWireRequestContext, DaemonWireResponse,
    UuidDaemonCorrelationIdGenerator, header_value, protocol_header, wire_json, wire_json_pretty,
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
        Self::ALL.into_iter().find(|channel| {
            channel.path().split('/').filter(|part| !part.is_empty()).eq(components.iter().copied())
        })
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
}

/// The WebSocket handshake a request asks for: `Upgrade: websocket`, one `Sec-WebSocket-Key` and
/// one `Sec-WebSocket-Version: 13`. Anything else is served as plain HTTP.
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

struct ServerShared {
    operations: Arc<dyn DaemonOperations>,
    application: Arc<DaemonApplication>,
    observation_channel: DaemonObservationChannelContext,
    request_guard: DaemonRequestGuard,
    barrier: Arc<DaemonShutdownResponseBarrier>,
    router: ContractRouter,
    maximum_web_socket_message_bytes: usize,
    correlation_generator: UuidDaemonCorrelationIdGenerator,
    clock: SharedClock,
    stopping: watch::Receiver<bool>,
    /// Every live connection holds a clone; the listener has stopped once none is left.
    connections: mpsc::Sender<()>,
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
    let request_guard = DaemonRequestGuard::new(token, logger);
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
            router: ContractRouter::standard(),
            maximum_web_socket_message_bytes: usize::try_from(maximum_web_socket_message_bytes).unwrap_or(usize::MAX),
            correlation_generator: UuidDaemonCorrelationIdGenerator,
            clock: clock.clone(),
            stopping,
            connections,
        });
        let listening_port = listener.local_addr().ok().map(|address| address.port());
        let mut server = OwnedTask::spawn(serve(listener, shared.clone()));
        let running = announce_listening(shared, listening_port, on_listening, control.clone(), logger);
        let control_loop = async {
            running.await;
            while let Some(event) = control_events.recv().await {
                match event {
                    ControlEvent::Listening => continue,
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
    // Every connection holds a sender; `recv` answers `None` once the last one has closed.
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
            TrailError::new(TrailErrorCode::HostTransportUnavailable, "The daemon listener did not expose its bound port.")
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

/// Stops accepting connections and asks every open one to finish what it is writing and close.
async fn stop_listener(stop: &watch::Sender<bool>, server: Option<OwnedTask<()>>) {
    stop.send_replace(true);
    if let Some(server) = server {
        server.value().await;
    }
}

/// Returns once the listener is stopping.
async fn until_stopping(stopping: &mut watch::Receiver<bool>) {
    // The sender lives in the transport for as long as anything is served.
    let _ = stopping.wait_for(|stopping| *stopping).await;
}

async fn serve(listener: TcpListener, shared: Arc<ServerShared>) {
    let mut stopping = shared.stopping.clone();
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
    let service = service_fn(move |request: Request<Incoming>| {
        let shared = service_shared.clone();
        async move { Ok::<_, Infallible>(handle(shared, request).await) }
    });
    let connection = http1::Builder::new()
        .title_case_headers(true)
        .serve_connection(TokioIo::new(stream), service)
        .with_upgrades();
    tokio::pin!(connection);
    let served = tokio::select! {
        served = connection.as_mut() => served,
        () = until_stopping(&mut stopping) => {
            connection.as_mut().graceful_shutdown();
            connection.await
        }
    };
    if let Err(error) = served {
        LOG.debug("Loopback connection ended with an error", &[("error", LogValue::error(&error))]);
    }
    drop(shared);
    drop(open);
}

async fn handle(shared: Arc<ServerShared>, request: Request<Incoming>) -> DaemonWireResponse {
    let mut response = route(shared, request).await;
    response.headers_mut().insert(header::SERVER, HeaderValue::from_static("Trail"));
    response
}

async fn route(shared: Arc<ServerShared>, request: Request<Incoming>) -> DaemonWireResponse {
    let method = request.method().as_str().to_owned();
    let path = request.uri().path().to_owned();
    let mut request = request;
    if method == "GET"
        && let Some(channel) = DaemonWebSocketChannel::resolve(&path)
        && let Some(key) = web_socket_key(request.headers())
    {
        match upgrade(&shared, channel, &key, request).await {
            Ok(response) => return response,
            Err(declined) => request = declined,
        }
    }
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
        DaemonCallConfirmationMiddleware::scope(&headers, serving_operation).await
    };
    let response = if DaemonCallerCancellationMiddleware::is_caller_scoped(&method, &path) {
        work.await
    } else {
        run_to_completion(work).await
    };
    if !DaemonShutdownResponseMiddleware::applies(&method, &path, response.status().as_u16()) {
        return response;
    }
    let barrier = shared.barrier.clone();
    let (parts, body) = response.into_parts();
    Response::from_parts(parts, body.on_finish(move || barrier.response_did_finish()))
}

fn empty_response(status: StatusCode) -> DaemonWireResponse {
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
                *response.status_mut() = StatusCode::from_u16(status).map_err(|_| DaemonHandlerFailure::ResponseMismatch)?;
                let fields = response.headers_mut();
                if let Some(content_type) = content_type {
                    let value = HeaderValue::from_str(&content_type).map_err(|_| DaemonHandlerFailure::ResponseMismatch)?;
                    fields.insert(header::CONTENT_TYPE, value);
                }
                for (name, value) in headers {
                    // The listener writes the length and the protocol version itself, once.
                    if name.eq_ignore_ascii_case(header::CONTENT_LENGTH.as_str())
                        || name.eq_ignore_ascii_case(DaemonWireHeaders::PROTOCOL_VERSION)
                    {
                        continue;
                    }
                    let name = HeaderName::from_bytes(name.as_bytes()).map_err(|_| DaemonHandlerFailure::ResponseMismatch)?;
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
    request: Request<Incoming>,
) -> DaemonWireResponse {
    let guard_headers = headers.clone();
    shared
        .request_guard
        .intercept(&guard_headers, operation.operation_id, async {
            let query = request.uri().query().map(str::to_owned);
            let input = read_input(operation, &parameters, query.as_deref(), &headers, request.into_body()).await?;
            let output = answer(&shared, operation, &headers, input).await?;
            if let Some(content_type) = output.content_type()
                && !accept_header_allows(&headers, content_type)
            {
                return Err(DaemonHandlerFailure::ResponseMismatch);
            }
            output.into_response()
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
    body: Incoming,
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
            let received = header_value(headers, header::CONTENT_TYPE.as_str()).and_then(|text| MediaType::parse(&text));
            if !request_body.content_types.iter().any(|option| content_type_matches(received.as_ref(), option)) {
                return Err(DaemonHandlerFailure::RequestMismatch);
            }
            collect_body(body).await.map_err(|_| DaemonHandlerFailure::RequestMismatch)?
        }
    };
    Ok(OperationInput { path, query, body })
}

/// The query items an operation declares, first value of a name: when it declares any and the query
/// is not empty, every item must be `name=value`.
fn read_query(names: &[&str], query: Option<&str>) -> Result<HashMap<String, String>, DaemonHandlerFailure> {
    let mut found = HashMap::new();
    let Some(query) = query.filter(|query| !query.is_empty() && !names.is_empty()) else { return Ok(found) };
    let mut rest = query;
    while !rest.is_empty() {
        let separator = rest.find(['=', '&']);
        let Some(index) = separator.filter(|index| rest.as_bytes()[*index] == b'=') else {
            return Err(DaemonHandlerFailure::RequestMismatch);
        };
        let key = unescape(&rest[..index]);
        rest = &rest[index + 1..];
        let (value, next) = match rest.find('&') {
            Some(end) => (&rest[..end], &rest[end + 1..]),
            None => (rest, ""),
        };
        rest = next;
        if names.contains(&key.as_str()) {
            found.entry(key).or_insert_with(|| unescape(value));
        }
    }
    Ok(found)
}

/// Percent-decoded text; text that does not decode reads as empty.
fn unescape(text: &str) -> String {
    let hex = |byte: Option<&u8>| byte.and_then(|byte| char::from(*byte).to_digit(16)).and_then(|digit| u8::try_from(digit).ok());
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

/// The whole body of a request.
async fn collect_body(mut body: Incoming) -> Result<Vec<u8>, hyper::Error> {
    let mut data = Vec::new();
    while let Some(frame) = std::future::poll_fn(|context| Pin::new(&mut body).poll_frame(context)).await {
        if let Ok(chunk) = frame?.into_data() {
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
    if operation.operation_id == "shutdownDaemon" {
        return Ok(shutdown_daemon(shared, &context).await);
    }
    let request = OperationRequest {
        path: input.path,
        query: input.query,
        body: input.body,
        correlation_id: context.correlation_id.clone(),
        protocol_version: context.protocol_version,
        client_name: DaemonWireRequestContext::client_name(),
        through_remote: false,
    };
    let Some(work) = shared.operations.serve(operation.operation_id, request) else {
        return Ok(error_output(shared, &not_served_error(operation.operation_id), Some(&context)));
    };
    match work.await {
        Ok(OperationReply { status, headers, body }) => {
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
        None => DaemonWireProtocol::negotiate(header_value(headers, DaemonWireHeaders::PROTOCOL_VERSION).as_deref())?,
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

/// `202` at once; the listener stops once that answer is written and the daemon drained.
async fn shutdown_daemon(shared: &ServerShared, context: &RequestContext) -> OperationOutput {
    let health = shared.application.health().await;
    let shutdown_task = shared.application.begin_shutdown();
    shared.barrier.register(shutdown_task);
    let body = trail_wire::shutdown(&health.daemon_boot_id, &context.correlation_id, context.protocol_version);
    match serde_json::to_value(&body) {
        Ok(body) => OperationOutput::Reply {
            status: 202,
            headers: ResponseHeaders::new(),
            body: OperationBody::Json(body),
            protocol_version: context.protocol_version,
        },
        Err(_) => error_output(shared, &trail_wire::unexpected_error(), Some(context)),
    }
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
            (MediaKind::Concrete(..), MediaKind::Any | MediaKind::AnySubtype(_)) | (MediaKind::AnySubtype(_), MediaKind::Any) => {
                false
            }
            (MediaKind::Any, _) => true,
            (MediaKind::AnySubtype(accepted), MediaKind::AnySubtype(offered) | MediaKind::Concrete(offered, _)) => {
                accepted.eq_ignore_ascii_case(offered)
            }
            (MediaKind::Concrete(accepted_type, accepted_subtype), MediaKind::Concrete(offered_type, offered_subtype)) => {
                accepted_type.eq_ignore_ascii_case(offered_type) && accepted_subtype.eq_ignore_ascii_case(offered_subtype)
            }
        }
    }
}

/// Answers a WebSocket handshake for `channel`: `Err` gives the request back when the guard
/// refuses it, to be served as plain HTTP.
async fn upgrade(
    shared: &Arc<ServerShared>,
    channel: DaemonWebSocketChannel,
    key: &str,
    mut request: Request<Incoming>,
) -> Result<DaemonWireResponse, Request<Incoming>> {
    let authorized = shared.request_guard.authorize(request.headers()).and_then(|selected| {
        if channel == DaemonWebSocketChannel::Observations {
            DaemonObservationChannelProtocol::validate(selected)?;
        }
        Ok(selected)
    });
    let selected = match authorized {
        Ok(selected) => selected,
        Err(_) => {
            WEB_SOCKET_LOG.debug(channel.rejection_message(), &[("error.type", LogValue::public("TrailError"))]);
            return Err(request);
        }
    };
    if channel != DaemonWebSocketChannel::Observations {
        return Ok(web_socket_not_served(channel, selected));
    }
    let accept = derive_accept_key(key.as_bytes());
    let upgrading = hyper::upgrade::on(&mut request);
    let connection = shared.clone();
    let open = shared.connection_guard();
    tokio::spawn(async move {
        let _open = open;
        match upgrading.await {
            Ok(upgraded) => run_observation_connection(connection, TokioIo::new(upgraded), selected).await,
            Err(error) => WEB_SOCKET_LOG.debug(
                "Observation channel WebSocket transport failed",
                &[("error.type", LogValue::public("UpgradeError")), ("error", LogValue::error(&error))],
            ),
        }
    });
    let mut response = Response::new(DaemonWireBody::empty());
    *response.status_mut() = StatusCode::SWITCHING_PROTOCOLS;
    let headers = response.headers_mut();
    headers.insert(DaemonWireHeaders::PROTOCOL_VERSION, protocol_header(selected));
    headers.insert(header::UPGRADE, HeaderValue::from_static("websocket"));
    if let Ok(accept) = HeaderValue::from_str(&accept) {
        headers.insert(header::SEC_WEBSOCKET_ACCEPT, accept);
    }
    headers.insert(header::CONNECTION, HeaderValue::from_static("upgrade"));
    Ok(response)
}

/// A channel of the contract this daemon does not serve, refused after the guard.
fn web_socket_not_served(channel: DaemonWebSocketChannel, selected: ProtocolVersion) -> DaemonWireResponse {
    let correlation_id = UuidDaemonCorrelationIdGenerator.make_correlation_id();
    let mapped = trail_wire::wire_error(&not_served_error(channel.as_str()), &correlation_id);
    let body = wire_json(&mapped.envelope).unwrap_or_default();
    let mut response = Response::new(DaemonWireBody::from_bytes(body));
    *response.status_mut() = StatusCode::from_u16(mapped.status_code).unwrap_or(StatusCode::SERVICE_UNAVAILABLE);
    response.headers_mut().insert(header::CONTENT_TYPE, HeaderValue::from_static("application/json"));
    response.headers_mut().insert(DaemonWireHeaders::PROTOCOL_VERSION, protocol_header(selected));
    response
}

/// One `/v0/observations` connection: `observe.welcome` first, then one task reads the client's
/// messages and one writes the connection's single outbound queue.
async fn run_observation_connection(
    shared: Arc<ServerShared>,
    stream: TokioIo<hyper::upgrade::Upgraded>,
    selected: ProtocolVersion,
) {
    let connection_id = format!("observations-ws-{}", uuid::Uuid::new_v4());
    let limit = shared.maximum_web_socket_message_bytes;
    let config = WebSocketConfig::default().max_frame_size(Some(limit)).max_message_size(Some(limit));
    let socket = WebSocketStream::from_raw_socket(stream, Role::Server, Some(config)).await;
    let resolver_application = shared.application.clone();
    let options = DaemonObservationChannelWireSessionOptions::new(
        shared.observation_channel.clone(),
        selected,
        limit,
        connection_id.clone(),
        Arc::new(move |selector: String| {
            let application = resolver_application.clone();
            Box::pin(async move {
                if let Ok(canonical) = DeviceId::parse(&selector) {
                    return Ok(canonical);
                }
                application.resolve_device_selector(&selector, DeviceSelectionScope::Started).await
            })
        }),
        WEB_SOCKET_LOG,
    );
    let session = match DaemonObservationChannelWireSession::new(options) {
        Ok(session) => session,
        Err(error) => {
            WEB_SOCKET_LOG.debug(
                "Observation channel WebSocket transport failed",
                &[("connection", LogValue::id(&connection_id)), ("error.type", LogValue::public(error.code))],
            );
            close_web_socket(socket, &shared.clock).await;
            return;
        }
    };
    session.start();
    let outbox = session.outbox();
    let (mut sink, mut stream) = socket.split();
    let mut stopping = shared.stopping.clone();
    // The first of the reader, the writer and the listener's stop to end ends the other two.
    let failure = {
        let reader = async {
            while let Some(message) = stream.next().await {
                match message? {
                    Message::Text(text) => session.receive_text(text.as_str()),
                    Message::Binary(_) => session.receive_binary(),
                    Message::Close(_) => break,
                    Message::Ping(_) | Message::Pong(_) | Message::Frame(_) => {}
                }
            }
            session.disconnect();
            Ok::<(), tokio_tungstenite::tungstenite::Error>(())
        };
        let writer = async {
            while let Some(message) = outbox.next().await {
                sink.send(Message::text(message.text)).await?;
                if message.terminal {
                    break;
                }
            }
            Ok::<(), tokio_tungstenite::tungstenite::Error>(())
        };
        tokio::pin!(reader);
        tokio::pin!(writer);
        tokio::select! {
            read = &mut reader => read.err(),
            written = &mut writer => written.err(),
            () = until_stopping(&mut stopping) => None,
        }
    };
    session.disconnect();
    if let Some(error) = failure {
        WEB_SOCKET_LOG.debug(
            "Observation channel WebSocket transport failed",
            &[
                ("connection", LogValue::id(&connection_id)),
                ("error.type", LogValue::public("WebSocketError")),
                ("error", LogValue::error(&error)),
            ],
        );
    }
    match sink.reunite(stream) {
        Ok(socket) => close_web_socket(socket, &shared.clock).await,
        Err(error) => WEB_SOCKET_LOG.debug(
            "Observation channel WebSocket transport failed",
            &[("connection", LogValue::id(&connection_id)), ("error", LogValue::error(&error))],
        ),
    }
    drop(shared);
}

/// Closes with `1000` and waits for the client's close, up to the close timeout.
async fn close_web_socket<S>(mut socket: WebSocketStream<S>, clock: &SharedClock)
where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin,
{
    let close = CloseFrame { code: CloseCode::Normal, reason: "".into() };
    if socket.send(Message::Close(Some(close))).await.is_err() {
        return;
    }
    let drain = async {
        while let Some(Ok(_)) = socket.next().await {}
    };
    tokio::select! {
        () = drain => {}
        () = clock.sleep_for(WEB_SOCKET_CLOSE_TIMEOUT) => {}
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
        let runtime = DaemonRuntimeService::new(DaemonRuntimeServiceConfiguration::new("boot-probes", Vec::new())).unwrap();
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
            "POST {path} HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nAuthorization: Bearer {}\r\nX-Trail-Protocol-Version: 0.5\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{{}}",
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
                "GET /v0/health HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nAuthorization: Bearer {}\r\nX-Trail-Protocol-Version: 0.5\r\n{extra}Connection: close\r\n\r\n",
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
        let read = |names: &'static [&'static str], query: &str| read_query(names, Some(query)).ok();
        assert_eq!(read(&["platform"], "platform=ios&platform=android"), Some(HashMap::from([("platform".into(), "ios".into())])));
        assert_eq!(read(&["platform"], "other=1&platform=a%20b+c"), Some(HashMap::from([("platform".into(), "a b+c".into())])));
        assert_eq!(read(&["platform"], "platform=ios&flag"), None);
        assert_eq!(read(&["platform"], "platform=ios&&x=1"), None);
        assert_eq!(read(&[], "flag"), Some(HashMap::new()));
        assert_eq!(read(&["approver"], ""), Some(HashMap::new()));
        assert_eq!(read(&["approver"], "approver=%ZZ"), Some(HashMap::from([("approver".into(), String::new())])));
        assert_eq!(read(&["approver"], "approver=a=b"), Some(HashMap::from([("approver".into(), "a=b".into())])));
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
