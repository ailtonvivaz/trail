//! What the capture proxy does with one app connection: read a request, forward it, pace and
//! observe both bodies, intercept a `CONNECT` with TLS and relay an upgraded protocol.

use std::collections::BTreeMap;
use std::error::Error as StdError;
use std::fmt;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, SystemTime};

use bytes::Bytes;
use futures_util::stream;
use http::header::{CONNECTION, CONTENT_DISPOSITION, CONTENT_ENCODING, CONTENT_TYPE, HOST, UPGRADE};
use http::{HeaderMap, HeaderValue, Method, Request, Response, StatusCode, Uri};
use http_body::{Body, Frame};
use http_body_util::combinators::UnsyncBoxBody;
use http_body_util::{BodyExt, Empty, StreamBody};
use hyper::body::Incoming;
use hyper::ext::ReasonPhrase;
use hyper::service::service_fn;
use hyper::upgrade::OnUpgrade;
use hyper_util::rt::TokioIo;
use rustls::ClientConfig;
use rustls::pki_types::ServerName;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::net::TcpStream;
use tokio::sync::{Notify, mpsc};
use tokio_rustls::{TlsAcceptor, TlsConnector};
use trail_base::{OwnedTask, SharedClock};
use trail_logging::{Area, LogValue, Logger};

use crate::network::network_body_capture::{NetworkBodyCapture, NetworkProxyObservation};
use crate::network::network_conditioner::{
    NetworkConditionCoordinator, NetworkConditionRejection, NetworkConditionTimingRecorder,
    NetworkConditionWaitScheduler, NetworkFlowConditioner,
};
use crate::network::network_direct_dns::{Nameserver, is_local_or_literal, resolve_direct_a};
use crate::network::network_proxy_certificate_authority::NetworkProxyCertificateAuthority;
use crate::network::network_proxy_event_pump::NetworkProxyEventOffer;
use crate::network::network_raw_tunnel_handler::relay_raw_tunnel;
use crate::support::text::{contains_control, is_trimmed};
use crate::support::url_components::UrlComponents;
use crate::support::wall_clock;
use crate::tools::network_event_models::{
    NetworkEvent, NetworkFailureKind, NetworkFailureStage, NetworkHeaders, NetworkTiming, NetworkTimingPhaseKind,
};

static LOG: Logger = Logger::new(Area::Daemon, "network-proxy");

/// Backpressure: the upstream stops being read while this much waits for the app (an app slower
/// than the server, or a response paced by a network condition).
pub(crate) const PAUSE_READING_AT_BYTES: usize = 512 * 1_024;
pub(crate) const RESUME_READING_AT_BYTES: usize = 128 * 1_024;
const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every critical section here leaves the state whole even if it panics.
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// What the connections of one proxy share.
pub(crate) struct ProxyContext {
    pub(crate) certificate_authority: Arc<NetworkProxyCertificateAuthority>,
    pub(crate) upstream_tls: Arc<ClientConfig>,
    pub(crate) conditioner: Arc<NetworkConditionCoordinator>,
    pub(crate) wait_scheduler: NetworkConditionWaitScheduler,
    pub(crate) direct_dns_nameservers: Arc<dyn Fn() -> Vec<Nameserver> + Send + Sync>,
    pub(crate) direct_dns_timeout: Duration,
    pub(crate) event_offer: NetworkProxyEventOffer,
    pub(crate) clock: SharedClock,
}

impl ProxyContext {
    fn emit(&self, event: NetworkEvent) {
        (self.event_offer)(NetworkProxyObservation::from(event));
    }

    /// Emits what `event` builds; an event the model refuses is only logged.
    fn emit_formed(&self, what: &'static str, event: trail_base::TrailResult<NetworkEvent>) {
        match event {
            Ok(event) => self.emit(event),
            Err(error) => LOG.debug(what, &[("error", LogValue::error(&error))]),
        }
    }

    fn failure(&self, flow_id: &str, stage: NetworkFailureStage, kind: NetworkFailureKind, code: &str, message: &str) {
        let message: String = message.chars().map(|c| if c.is_control() { ' ' } else { c }).take(1_024).collect();
        self.emit_formed(
            "Failed to form network proxy failure event",
            NetworkEvent::failure(
                flow_id,
                wall_clock(),
                Some(self.clock.now()),
                stage,
                Some(kind),
                Some(code.to_owned()),
                message,
            ),
        );
    }
}

/// The server a request is for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NetworkProxyTarget {
    pub scheme: &'static str,
    pub host: String,
    pub port: u16,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NetworkProxyTargetError {
    InvalidRequestTarget,
    UnsupportedScheme,
    InvalidConnectAuthority,
}

impl fmt::Display for NetworkProxyTargetError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{self:?}")
    }
}

impl StdError for NetworkProxyTargetError {}

impl NetworkProxyTarget {
    pub fn authority(&self) -> String {
        let default_port = if self.scheme == "https" { 443 } else { 80 };
        let host = if self.host.contains(':') { format!("[{}]", self.host) } else { self.host.clone() };
        if self.port == default_port { host } else { format!("{host}:{}", self.port) }
    }

    pub fn connect_authority(authority: &str) -> Result<Self, NetworkProxyTargetError> {
        let invalid = NetworkProxyTargetError::InvalidConnectAuthority;
        let (host, raw_port) = match authority.strip_prefix('[').and_then(|rest| rest.split_once(']')) {
            Some((host, "")) => (host, None),
            Some((host, suffix)) => (host, Some(suffix.strip_prefix(':').ok_or(invalid)?)),
            None => {
                let mut parts = authority.split(':');
                let host = parts.next().unwrap_or_default();
                let port = parts.next();
                if parts.next().is_some() {
                    return Err(invalid);
                }
                (host, port)
            }
        };
        if host.is_empty() || host.len() > 255 || !is_trimmed(host) || contains_control(host) {
            return Err(invalid);
        }
        let port = match raw_port {
            Some(raw) => raw.parse::<u16>().ok().filter(|port| *port > 0).ok_or(invalid)?,
            None => 443,
        };
        Ok(Self { scheme: "https", host: host.to_owned(), port })
    }

    /// The server and the origin-form of an absolute `http` or `https` request.
    pub fn absolute_request(uri: &str) -> Result<(Self, String), NetworkProxyTargetError> {
        let invalid = NetworkProxyTargetError::InvalidRequestTarget;
        let components = UrlComponents::parse(uri).ok_or(invalid)?;
        let scheme = components.scheme.as_deref().ok_or(invalid)?.to_ascii_lowercase();
        let host = components.host.as_deref().filter(|host| !host.is_empty()).ok_or(invalid)?;
        let host = host.strip_prefix('[').and_then(|h| h.strip_suffix(']')).unwrap_or(host).to_owned();
        let scheme = match scheme.as_str() {
            "http" => "http",
            "https" => "https",
            _ => return Err(NetworkProxyTargetError::UnsupportedScheme),
        };
        let port = match components.port {
            Some(port) => u16::try_from(port).map_err(|_| invalid)?,
            None if scheme == "https" => 443,
            None => 80,
        };
        let mut origin = components.percent_encoded_path.clone();
        if origin.is_empty() {
            origin.push('/');
        }
        if let Some(query) = &components.percent_encoded_query {
            origin.push('?');
            origin.push_str(query);
        }
        Ok((Self { scheme, host, port }, origin))
    }

    /// The URL of a request read inside this target's tunnel.
    pub fn request_url(&self, origin_uri: &str) -> String {
        let slash = if origin_uri.starts_with('/') { "" } else { "/" };
        format!("{}://{}{slash}{origin_uri}", self.scheme, self.authority())
    }
}

/// How a flow ended, shared by its app side and its upstream side. After the response and timing
/// are emitted, connection errors (an app or server closing TLS without close_notify) belong to
/// the connection, not the flow: reported as failures they marked finished requests as failed.
/// Before that, only the first failure is the flow's; the echoes of the same teardown on the
/// other side go to the debug log.
#[derive(Debug, Default)]
pub struct NetworkFlowOutcome {
    state: Mutex<OutcomeState>,
}

#[derive(Debug, Default, Clone, Copy)]
struct OutcomeState {
    complete: bool,
    failed: bool,
}

impl NetworkFlowOutcome {
    pub fn is_complete(&self) -> bool {
        lock(&self.state).complete
    }

    pub fn mark_complete(&self) {
        lock(&self.state).complete = true;
    }

    /// True for the one failure the flow reports.
    pub fn claim_failure(&self) -> bool {
        let mut state = lock(&self.state);
        if state.complete || state.failed {
            return false;
        }
        state.failed = true;
        true
    }
}

/// Reports the app hanging up: dropped with the flow neither complete nor failed, the app closed
/// its connection (or the proxy stopped) before the response arrived.
struct FlowGuard {
    context: Arc<ProxyContext>,
    flow_id: String,
    outcome: Arc<NetworkFlowOutcome>,
}

impl Drop for FlowGuard {
    fn drop(&mut self) {
        if self.outcome.claim_failure() {
            self.context.failure(
                &self.flow_id,
                NetworkFailureStage::Response,
                NetworkFailureKind::Cancelled,
                "ConnectionClosed",
                "The app closed its connection before the response arrived",
            );
        }
    }
}

/// A connection error that ends the app's connection without an answer.
#[derive(Debug)]
pub(crate) struct ProxyConnectionError(String);

impl fmt::Display for ProxyConnectionError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl StdError for ProxyConnectionError {}

fn described(error: &(dyn StdError + 'static)) -> String {
    let mut message = error.to_string();
    let mut source = error.source();
    while let Some(cause) = source {
        message.push_str(": ");
        message.push_str(&cause.to_string());
        source = cause.source();
    }
    message
}

type ProxyBody = UnsyncBoxBody<Bytes, ProxyConnectionError>;

/// What takes the connection over once the HTTP exchange of an upgrade or a `CONNECT` is done.
enum Takeover {
    Tunnel { downstream: OnUpgrade, target: NetworkProxyTarget, flow_id: String },
    Raw { downstream: OnUpgrade, upstream: OnUpgrade, upstream_connection: OwnedTask<()> },
}

trait Stream: AsyncRead + AsyncWrite + Send + Unpin {}
impl<T: AsyncRead + AsyncWrite + Send + Unpin> Stream for T {}

/// Serves one accepted app connection until it ends, through every tunnel it opens.
pub(crate) async fn serve_connection(context: Arc<ProxyContext>, stream: TcpStream) {
    let mut io: Box<dyn Stream> = Box::new(stream);
    let mut fixed_target: Option<NetworkProxyTarget> = None;
    loop {
        let takeover: Arc<Mutex<Option<Takeover>>> = Arc::default();
        let requests = Arc::new(AtomicUsize::new(0));
        let service = {
            let (context, takeover, requests, fixed_target) =
                (context.clone(), takeover.clone(), requests.clone(), fixed_target.clone());
            service_fn(move |request: Request<Incoming>| {
                requests.fetch_add(1, Ordering::SeqCst);
                exchange(context.clone(), fixed_target.clone(), takeover.clone(), request)
            })
        };
        let served = hyper::server::conn::http1::Builder::new()
            .preserve_header_case(true)
            .auto_date_header(false)
            .serve_connection(TokioIo::new(io), service)
            .with_upgrades()
            .await;
        if let Err(error) = served {
            // With a request in flight its guard already reported the hang-up.
            if requests.load(Ordering::SeqCst) == 0 {
                LOG.debug("Connection closed before any Network request", &[("error", LogValue::error(&error))]);
            } else {
                LOG.debug("Network proxy connection ended with an error", &[("error", LogValue::error(&error))]);
            }
        } else if let Some(target) = &fixed_target
            && requests.load(Ordering::SeqCst) == 0
        {
            LOG.debug("Network proxy tunnel closed with no request", &[("host", LogValue::private(&target.host))]);
        }
        let Some(takeover) = lock(&takeover).take() else { return };
        match takeover {
            Takeover::Tunnel { downstream, target, flow_id } => {
                let Some(tunnel) = intercept(&context, downstream, &target, &flow_id).await else { return };
                io = tunnel;
                fixed_target = Some(target);
            }
            Takeover::Raw { downstream, upstream, upstream_connection } => {
                match tokio::join!(downstream, upstream) {
                    (Ok(downstream), Ok(upstream)) => {
                        relay_raw_tunnel(TokioIo::new(downstream), TokioIo::new(upstream), &LOG).await;
                    }
                    (Err(error), _) | (_, Err(error)) => LOG.debug(
                        "Failed to install upgraded network proxy tunnel",
                        &[("error", LogValue::error(&error))],
                    ),
                }
                drop(upstream_connection);
                return;
            }
        }
    }
}

/// Terminates the TLS of an accepted `CONNECT` with a leaf for its host.
async fn intercept(
    context: &Arc<ProxyContext>,
    downstream: OnUpgrade,
    target: &NetworkProxyTarget,
    flow_id: &str,
) -> Option<Box<dyn Stream>> {
    let upgraded = match downstream.await {
        Ok(upgraded) => upgraded,
        Err(error) => {
            LOG.debug("Network proxy tunnel was not opened", &[("error", LogValue::error(&error))]);
            return None;
        }
    };
    let (authority, host) = (context.certificate_authority.clone(), target.host.clone());
    let identity = tokio::task::spawn_blocking(move || authority.identity(&host, SystemTime::now())).await;
    let identity = match identity {
        Ok(Ok(identity)) => identity,
        Ok(Err(error)) => {
            LOG.debug("Failed to prepare TLS interception identity", &[("error", LogValue::error(&error))]);
            context.failure(
                flow_id,
                NetworkFailureStage::Tls,
                NetworkFailureKind::Tls,
                "CertificateAuthority",
                &described(&error),
            );
            return None;
        }
        Err(error) => {
            LOG.debug("Preparing the TLS identity was interrupted", &[("error", LogValue::error(&error))]);
            return None;
        }
    };
    match TlsAcceptor::from(identity.server_config).accept(TokioIo::new(upgraded)).await {
        Ok(tls) => {
            LOG.debug(
                "Network proxy installed TLS for a tunnel",
                &[("flow", LogValue::id(&flow_id)), ("host", LogValue::private(&target.host))],
            );
            Some(Box::new(tls))
        }
        Err(error) => {
            refused_tunnel(context, target, &error);
            None
        }
    }
}

/// The handshake ended before a request: the `CONNECT` the app sent is the only request there is,
/// so that is what shows. A refusal (a TLS alert, as from certificate pinning) is a TLS failure;
/// the app closing or resetting mid-handshake (as when a screen drops its image loads) is a
/// cancellation.
fn refused_tunnel(context: &ProxyContext, target: &NetworkProxyTarget, error: &std::io::Error) {
    let refusal = error.get_ref().is_some_and(|inner| inner.downcast_ref::<rustls::Error>().is_some());
    let flow_id = uuid::Uuid::new_v4().to_string();
    context.emit_formed(
        "Failed to form refused tunnel events",
        NetworkEvent::request(
            flow_id.as_str(),
            wall_clock(),
            Some(context.clock.now()),
            "CONNECT",
            format!("https://{}", target.authority()),
            NetworkHeaders::new(),
            None,
        ),
    );
    context.failure(
        &flow_id,
        NetworkFailureStage::Tls,
        if refusal { NetworkFailureKind::Tls } else { NetworkFailureKind::Cancelled },
        "TlsHandshakeFailed",
        &described(error),
    );
}

/// One request and what answers it.
async fn exchange(
    context: Arc<ProxyContext>,
    fixed_target: Option<NetworkProxyTarget>,
    takeover: Arc<Mutex<Option<Takeover>>>,
    mut request: Request<Incoming>,
) -> Result<Response<ProxyBody>, ProxyConnectionError> {
    if request.method() == Method::CONNECT {
        let authority = request.uri().authority().map(|authority| authority.as_str().to_owned());
        let target =
            NetworkProxyTarget::connect_authority(authority.as_deref().unwrap_or_default()).map_err(refused)?;
        LOG.debug("Network proxy accepted a tunnel", &[("host", LogValue::private(&target.host))]);
        let downstream = hyper::upgrade::on(&mut request);
        let flow_id = uuid::Uuid::new_v4().to_string();
        *lock(&takeover) = Some(Takeover::Tunnel { downstream, target, flow_id });
        return Ok(Response::new(Empty::new().map_err(|never| match never {}).boxed_unsync()));
    }

    let uri = request.uri().to_string();
    let (target, origin, url) = match &fixed_target {
        Some(target) => (target.clone(), uri.clone(), target.request_url(&uri)),
        None => {
            let (target, origin) = NetworkProxyTarget::absolute_request(&uri).map_err(refused)?;
            (target, origin, uri.clone())
        }
    };
    let conditioner = context.conditioner.admit_flow();
    let flow = Flow::new(&context, &request, url, conditioner);
    let allows_upgrade = contains_token(request.headers(), &CONNECTION, "upgrade")
        && request.headers().get(UPGRADE).is_some_and(|value| !value.is_empty());
    let downstream_upgrade = allows_upgrade.then(|| hyper::upgrade::on(&mut request));
    LOG.debug(
        "Network proxy read a request head",
        &[("flow", LogValue::id(&flow.flow_id)), ("host", LogValue::private(&target.host))],
    );
    let guard = FlowGuard { context: context.clone(), flow_id: flow.flow_id.clone(), outcome: flow.outcome.clone() };

    let (mut head, body) = request.into_parts();
    if let Some(rejection) = flow.conditioner.rejection {
        // Read the request to completion so the immutable request event and any captured body are
        // persisted before this flow is closed by offline or loss.
        let capture = read_to_end(&flow, body).await?;
        flow.emit_request(&context, &capture);
        emit_rejection(&context, &flow, rejection);
        return Err(ProxyConnectionError(rejection.message().to_owned()));
    }

    head.uri = origin.parse::<Uri>().map_err(|error| refused_target(&context, &flow, &error))?;
    head.version = http::Version::HTTP_11;
    head.headers.remove("proxy-authorization");
    head.headers.remove("proxy-connection");
    let host = HeaderValue::from_str(&target.authority()).map_err(|error| refused_target(&context, &flow, &error))?;
    head.headers.insert(HOST, host);
    if !allows_upgrade {
        head.headers.insert(CONNECTION, HeaderValue::from_static("close"));
    }

    // A request without a body is whole as soon as its head is.
    let (upstream_body, upload) = if body.is_end_stream() {
        flow.emit_request(&context, &flow.body_capture());
        (Empty::new().map_err(|never| match never {}).boxed_unsync(), None)
    } else {
        let (chunks, receiver) = mpsc::channel::<Result<Frame<Bytes>, ProxyConnectionError>>(1);
        let forwarded = StreamBody::new(Box::pin(stream::unfold(receiver, |mut receiver| async move {
            receiver.recv().await.map(|frame| (frame, receiver))
        })));
        (forwarded.boxed_unsync(), Some((body, chunks)))
    };

    let (mut sender, connection) = connect(&context, &target, &flow).await?;
    let upload = upload.map(|(body, chunks)| {
        let (context, flow) = (context.clone(), flow.clone());
        OwnedTask::spawn(async move { pump_request(&context, &flow, body, chunks).await })
    });
    let upstream_request = Request::from_parts(head, upstream_body);
    let mut response = match sender.send_request(upstream_request).await {
        Ok(response) => response,
        Err(error) => {
            // An https flow that fails before the response head failed in TLS.
            let (stage, kind) = if target.scheme == "https" {
                (NetworkFailureStage::Tls, NetworkFailureKind::Tls)
            } else {
                (NetworkFailureStage::Response, NetworkFailureKind::Connection)
            };
            return Err(flow.fail(&context, stage, kind, "UpstreamError", &error));
        }
    };

    let upgrading = response.status() == StatusCode::SWITCHING_PROTOCOLS && allows_upgrade;
    let upstream_upgrade = upgrading.then(|| hyper::upgrade::on(&mut response));
    let (mut parts, incoming) = response.into_parts();
    if !upgrading {
        parts.headers.insert(CONNECTION, HeaderValue::from_static("close"));
    }
    let round_trip = flow.conditioner.reserve_round_trip();
    flow.timing.record(NetworkTimingPhaseKind::Wait, round_trip, context.clock.now());
    let observed = ResponseHead::new(&parts);

    if upgrading {
        flow.complete(&context, &observed, &flow.body_capture());
        if round_trip > 0 {
            context.wait_scheduler.schedule(round_trip).await;
        }
        if let (Some(downstream), Some(upstream)) = (downstream_upgrade, upstream_upgrade) {
            *lock(&takeover) = Some(Takeover::Raw { downstream, upstream, upstream_connection: connection });
        }
        return Ok(Response::from_parts(parts, Empty::new().map_err(|never| match never {}).boxed_unsync()));
    }

    let response_body = if incoming.is_end_stream() {
        flow.complete(&context, &observed, &flow.body_capture());
        Empty::new().map_err(|never| match never {}).boxed_unsync()
    } else {
        paced_body(
            &context,
            &flow,
            observed,
            incoming,
            Held { _guard: guard, _upload: upload, _connection: connection },
        )
    };
    if round_trip > 0 {
        context.wait_scheduler.schedule(round_trip).await;
    }
    Ok(Response::from_parts(parts, response_body))
}

fn refused(error: NetworkProxyTargetError) -> ProxyConnectionError {
    LOG.debug("Connection closed before any Network request", &[("error", LogValue::error(&error))]);
    ProxyConnectionError(error.to_string())
}

fn refused_target(context: &ProxyContext, flow: &Flow, error: &(dyn StdError + 'static)) -> ProxyConnectionError {
    if flow.outcome.claim_failure() {
        context.failure(
            &flow.flow_id,
            NetworkFailureStage::Request,
            NetworkFailureKind::Connection,
            "InvalidRequestTarget",
            &described(error),
        );
    }
    ProxyConnectionError(error.to_string())
}

fn emit_rejection(context: &ProxyContext, flow: &Flow, rejection: NetworkConditionRejection) {
    if flow.outcome.claim_failure() {
        context.failure(
            &flow.flow_id,
            NetworkFailureStage::Proxy,
            NetworkFailureKind::Proxy,
            rejection.code(),
            rejection.message(),
        );
    }
}

fn contains_token(headers: &HeaderMap, name: &http::HeaderName, token: &str) -> bool {
    headers.get_all(name).iter().any(|value| {
        value.to_str().is_ok_and(|value| value.split(',').any(|candidate| candidate.trim().eq_ignore_ascii_case(token)))
    })
}

fn event_headers(headers: &HeaderMap) -> NetworkHeaders {
    let mut result = BTreeMap::new();
    for (name, value) in headers {
        result
            .entry(name.as_str().to_owned())
            .or_insert_with(Vec::new)
            .push(String::from_utf8_lossy(value.as_bytes()).into_owned());
    }
    result
}

fn header_text(headers: &HeaderMap, name: http::HeaderName) -> Option<String> {
    headers.get(name).map(|value| String::from_utf8_lossy(value.as_bytes()).into_owned())
}

/// What is kept of one request while it and its response stream through.
struct Flow {
    flow_id: String,
    started_at: u64,
    method: String,
    url: String,
    headers: NetworkHeaders,
    content_type: Option<String>,
    content_encoding: Option<String>,
    content_disposition: Option<String>,
    conditioner: NetworkFlowConditioner,
    timing: NetworkConditionTimingRecorder,
    outcome: Arc<NetworkFlowOutcome>,
}

/// The parts of a response head its event and its body's capture need.
struct ResponseHead {
    status: i64,
    reason: Option<String>,
    headers: NetworkHeaders,
    content_type: Option<String>,
    content_encoding: Option<String>,
    content_disposition: Option<String>,
}

impl ResponseHead {
    fn new(parts: &http::response::Parts) -> Self {
        let reason = parts
            .extensions
            .get::<ReasonPhrase>()
            .map(|phrase| String::from_utf8_lossy(phrase.as_bytes()).into_owned())
            .or_else(|| parts.status.canonical_reason().map(str::to_owned));
        Self {
            status: i64::from(parts.status.as_u16()),
            reason: reason.filter(|reason| !reason.is_empty()),
            headers: event_headers(&parts.headers),
            content_type: header_text(&parts.headers, CONTENT_TYPE),
            content_encoding: header_text(&parts.headers, CONTENT_ENCODING),
            content_disposition: header_text(&parts.headers, CONTENT_DISPOSITION),
        }
    }
}

impl Flow {
    fn new(
        context: &ProxyContext,
        request: &Request<Incoming>,
        url: String,
        conditioner: NetworkFlowConditioner,
    ) -> Arc<Self> {
        let started_at = context.clock.now();
        let headers = request.headers();
        Arc::new(Self {
            flow_id: uuid::Uuid::new_v4().to_string(),
            started_at,
            method: request.method().as_str().to_owned(),
            url,
            headers: event_headers(headers),
            content_type: header_text(headers, CONTENT_TYPE),
            content_encoding: header_text(headers, CONTENT_ENCODING),
            content_disposition: header_text(headers, CONTENT_DISPOSITION),
            conditioner,
            timing: NetworkConditionTimingRecorder::new(started_at),
            outcome: Arc::default(),
        })
    }

    fn body_capture(&self) -> NetworkBodyCapture {
        NetworkBodyCapture::default()
    }

    /// Reports the flow's failure when it is the first, and ends the connection.
    fn fail(
        &self,
        context: &ProxyContext,
        stage: NetworkFailureStage,
        kind: NetworkFailureKind,
        code: &str,
        error: &(dyn StdError + 'static),
    ) -> ProxyConnectionError {
        let message = described(error);
        if self.outcome.claim_failure() {
            context.failure(&self.flow_id, stage, kind, code, &message);
        } else {
            LOG.debug(
                "Connection error after the Network flow ended",
                &[("flow", LogValue::id(&self.flow_id)), ("error", LogValue::private(&message))],
            );
        }
        ProxyConnectionError(message)
    }

    fn emit_request(&self, context: &ProxyContext, capture: &NetworkBodyCapture) {
        let body = capture.captured_body(
            self.content_type.as_deref(),
            self.content_encoding.as_deref(),
            self.content_disposition.as_deref(),
            Some(&self.url),
        );
        let event = body.as_ref().map(|body| body.summary(None)).transpose().and_then(|summary| {
            NetworkEvent::request(
                self.flow_id.as_str(),
                wall_clock(),
                Some(self.started_at),
                self.method.as_str(),
                self.url.as_str(),
                self.headers.clone(),
                summary,
            )
        });
        match event {
            Ok(event) => (context.event_offer)(NetworkProxyObservation::new(event, body)),
            Err(error) => LOG.debug("Failed to form network request event", &[("error", LogValue::error(&error))]),
        }
    }

    /// The response and its timing: the whole response is here, so the flow is complete.
    fn complete(&self, context: &ProxyContext, head: &ResponseHead, capture: &NetworkBodyCapture) {
        let ended_at = context.clock.now();
        let body = capture.captured_body(
            head.content_type.as_deref(),
            head.content_encoding.as_deref(),
            head.content_disposition.as_deref(),
            Some(&self.url),
        );
        let events = body.as_ref().map(|body| body.summary(None)).transpose().and_then(|summary| {
            let response = NetworkEvent::response(
                self.flow_id.as_str(),
                wall_clock(),
                Some(ended_at),
                head.status,
                head.reason.clone(),
                head.headers.clone(),
                summary,
            )?;
            let total_milliseconds = ended_at.saturating_sub(self.started_at) as f64 / 1_000_000.0;
            let timing = NetworkEvent::timing(
                self.flow_id.as_str(),
                wall_clock(),
                Some(ended_at),
                NetworkTiming::new(Some(total_milliseconds), self.timing.phases()?)?,
            )?;
            Ok((response, timing))
        });
        match events {
            Ok((response, timing)) => {
                self.outcome.mark_complete();
                (context.event_offer)(NetworkProxyObservation::new(response, body));
                context.emit(timing);
            }
            Err(error) => {
                LOG.debug("Failed to form network response events", &[("error", LogValue::error(&error))]);
            }
        }
    }
}

async fn read_to_end(flow: &Flow, mut body: Incoming) -> Result<NetworkBodyCapture, ProxyConnectionError> {
    let mut capture = flow.body_capture();
    while let Some(frame) = body.frame().await {
        // The app left mid-request: the flow's guard reports the hang-up.
        let frame = frame.map_err(|error| ProxyConnectionError(described(&error)))?;
        if let Some(data) = frame.data_ref() {
            capture.observe(data);
        }
    }
    Ok(capture)
}

/// Forwards the app's request body, paced, and emits the request once it is whole.
async fn pump_request(
    context: &ProxyContext,
    flow: &Flow,
    mut body: Incoming,
    chunks: mpsc::Sender<Result<Frame<Bytes>, ProxyConnectionError>>,
) {
    let mut capture = flow.body_capture();
    let mut emitted = false;
    let mut upstream_reads = true;
    while let Some(frame) = body.frame().await {
        let frame = match frame {
            Ok(frame) => frame,
            Err(error) => {
                // Never end the upstream's body as if it were whole.
                let failure = ProxyConnectionError(described(&error));
                if chunks.send(Err(failure)).await.is_err() {
                    LOG.debug("Upstream had already left a broken request", &[("flow", LogValue::id(&flow.flow_id))]);
                }
                return;
            }
        };
        let mut delay = 0;
        if let Some(data) = frame.data_ref() {
            capture.observe(data);
            delay = flow.conditioner.reserve_upload(data.len());
            flow.timing.record(NetworkTimingPhaseKind::Upload, delay, context.clock.now());
        }
        if body.is_end_stream() {
            flow.emit_request(context, &capture);
            emitted = true;
        }
        if delay > 0 {
            context.wait_scheduler.schedule(delay).await;
        }
        if upstream_reads && chunks.send(Ok(frame)).await.is_err() {
            // The upstream answered without the rest; it is still read for the request's event.
            upstream_reads = false;
        }
    }
    if !emitted {
        flow.emit_request(context, &capture);
    }
}

async fn connect(
    context: &ProxyContext,
    target: &NetworkProxyTarget,
    flow: &Flow,
) -> Result<(hyper::client::conn::http1::SendRequest<ProxyBody>, OwnedTask<()>), ProxyConnectionError> {
    let mut hosts = Vec::new();
    if !is_local_or_literal(&target.host) {
        let nameservers = (context.direct_dns_nameservers)();
        hosts = resolve_direct_a(&target.host, &nameservers, context.direct_dns_timeout).await;
    }
    if hosts.is_empty() {
        hosts.push(target.host.clone());
    }
    let started_at = context.clock.now();
    let mut failure = std::io::Error::other("no address to connect to");
    let mut connected = None;
    for host in &hosts {
        match tokio::time::timeout(CONNECT_TIMEOUT, TcpStream::connect((host.as_str(), target.port))).await {
            Ok(Ok(stream)) => {
                connected = Some(stream);
                break;
            }
            Ok(Err(error)) => failure = error,
            Err(_) => failure = std::io::Error::new(std::io::ErrorKind::TimedOut, "the connection timed out"),
        }
    }
    let Some(stream) = connected else {
        LOG.debug(
            "Network proxy upstream connect failed",
            &[("flow", LogValue::id(&flow.flow_id)), ("error", LogValue::error(&failure))],
        );
        return Err(flow.fail(
            context,
            NetworkFailureStage::Connect,
            NetworkFailureKind::Connection,
            "ConnectFailed",
            &failure,
        ));
    };
    let elapsed = context.clock.now().saturating_sub(started_at) / 1_000_000;
    LOG.debug(
        "Network proxy connected upstream",
        &[("flow", LogValue::id(&flow.flow_id)), ("elapsed.ms", LogValue::public(elapsed))],
    );
    let tls_failure = |error: &(dyn StdError + 'static)| {
        flow.fail(context, NetworkFailureStage::Tls, NetworkFailureKind::Tls, "TlsHandshakeFailed", error)
    };
    let io: Box<dyn Stream> = if target.scheme == "https" {
        let name = ServerName::try_from(target.host.clone()).map_err(|error| tls_failure(&error))?;
        let tls = TlsConnector::from(context.upstream_tls.clone()).connect(name, stream);
        Box::new(tls.await.map_err(|error| tls_failure(&error))?)
    } else {
        Box::new(stream)
    };
    let (sender, connection) = hyper::client::conn::http1::Builder::new()
        .preserve_header_case(true)
        .handshake(TokioIo::new(io))
        .await
        .map_err(|error| {
            flow.fail(context, NetworkFailureStage::Response, NetworkFailureKind::Connection, "UpstreamError", &error)
        })?;
    let flow_id = flow.flow_id.clone();
    let connection = OwnedTask::spawn(async move {
        if let Err(error) = connection.with_upgrades().await {
            LOG.debug(
                "Upstream connection ended with an error",
                &[("flow", LogValue::id(&flow_id)), ("error", LogValue::error(&error))],
            );
        }
    });
    Ok((sender, connection))
}

/// What lives as long as the response body on its way to the app.
struct Held {
    _guard: FlowGuard,
    _upload: Option<OwnedTask<()>>,
    _connection: OwnedTask<()>,
}

struct Queued {
    frame: Result<Frame<Bytes>, ProxyConnectionError>,
    delay: u64,
    bytes: usize,
}

/// The bytes read from the upstream and not yet handed to the app.
#[derive(Default)]
struct Backlog {
    bytes: AtomicUsize,
    drained: Notify,
}

impl Backlog {
    /// Counts a part before it is queued, so the app never releases bytes that are not counted yet.
    /// Whether the reader must pause.
    fn add(&self, bytes: usize) -> bool {
        self.bytes.fetch_add(bytes, Ordering::SeqCst) + bytes >= PAUSE_READING_AT_BYTES
    }

    async fn wait_until_drained(&self) {
        while self.bytes.load(Ordering::SeqCst) > RESUME_READING_AT_BYTES {
            self.drained.notified().await;
        }
    }

    fn release(&self, bytes: usize) {
        if self.bytes.fetch_sub(bytes, Ordering::SeqCst) - bytes <= RESUME_READING_AT_BYTES {
            self.drained.notify_one();
        }
    }
}

/// The response body: the upstream is read on its own, so the flow completes when the whole
/// response is here, before its tail reaches the app (an app closes as soon as its last byte
/// arrives, and that must not race the flow into a cancellation). A paced part holds everything
/// behind it, and the paced tail keeps its schedule after the server left.
fn paced_body(
    context: &Arc<ProxyContext>,
    flow: &Arc<Flow>,
    head: ResponseHead,
    incoming: Incoming,
    held: Held,
) -> ProxyBody {
    let (parts, queue) = mpsc::unbounded_channel::<Queued>();
    let backlog = Arc::new(Backlog::default());
    let reader = {
        let (context, flow, backlog) = (context.clone(), flow.clone(), backlog.clone());
        OwnedTask::spawn(async move { read_response(&context, &flow, &head, incoming, &parts, &backlog).await })
    };
    let state = (queue, backlog, context.wait_scheduler.clone(), held, reader);
    let frames = stream::unfold(state, |mut state| async move {
        let part = state.0.recv().await?;
        if part.delay > 0 {
            state.2.schedule(part.delay).await;
        }
        state.1.release(part.bytes);
        Some((part.frame, state))
    });
    StreamBody::new(Box::pin(frames)).boxed_unsync()
}

async fn read_response(
    context: &ProxyContext,
    flow: &Flow,
    head: &ResponseHead,
    mut incoming: Incoming,
    parts: &mpsc::UnboundedSender<Queued>,
    backlog: &Backlog,
) {
    let mut capture = flow.body_capture();
    let mut completed = false;
    while let Some(frame) = incoming.frame().await {
        let frame = match frame {
            Ok(frame) => frame,
            Err(error) => {
                // A server closing after the whole response arrived ends only the upstream: the
                // queued tail still goes to the app.
                if completed {
                    return;
                }
                let failure = flow.fail(
                    context,
                    NetworkFailureStage::Response,
                    NetworkFailureKind::Connection,
                    "UpstreamError",
                    &error,
                );
                if parts.send(Queued { frame: Err(failure), delay: 0, bytes: 0 }).is_err() {
                    LOG.debug("The app left a failed response", &[("flow", LogValue::id(&flow.flow_id))]);
                }
                return;
            }
        };
        let (mut delay, mut bytes) = (0, 0);
        if let Some(data) = frame.data_ref() {
            capture.observe(data);
            bytes = data.len();
            delay = flow.conditioner.reserve_download(bytes);
            flow.timing.record(NetworkTimingPhaseKind::Download, delay, context.clock.now());
        }
        if !completed && incoming.is_end_stream() {
            flow.complete(context, head, &capture);
            completed = true;
        }
        let is_full = backlog.add(bytes);
        if parts.send(Queued { frame: Ok(frame), delay, bytes }).is_err() {
            return;
        }
        if is_full {
            backlog.wait_until_drained().await;
        }
    }
    if !completed {
        flow.complete(context, head, &capture);
    }
}
