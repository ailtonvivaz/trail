//! HTTP/1.1 over loopback: connection reuse, headers, deadlines, the protocol check and the error
//! mapping every operation shares.

use std::borrow::Cow;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use bytes::Bytes;
use http_body_util::{BodyExt as _, Full};
use hyper::client::conn::http1::SendRequest;
use hyper::header::HeaderMap;
use hyper::{Request, Response, StatusCode, body::Incoming};
use hyper_util::rt::TokioIo;
use percent_encoding::{percent_decode_str, utf8_percent_encode};
use serde::Serialize;
use serde::de::DeserializeOwned;
use trail_api::ProtocolVersion;
use trail_base::{ContinuousRuntimeClock, SharedClock};
use trail_logging::{Area, LogValue, Logger};

use super::endpoint::{DaemonEndpoint, TrailCallConfirmation, UNRESERVED};
use crate::{TrailClientError, TrailClientErrorCode, TrailClientResult};

static LOG: Logger = Logger::new(Area::Client, "wire");

/// The budget of an ordinary request, so bootstrap and capability calls fail fast.
pub const REQUEST_TIMEOUT: Duration = Duration::from_secs(60);
/// The budget of an operation whose provider deadline is longer (a cold Simulator or Emulator start).
pub const LONG_REQUEST_TIMEOUT: Duration = Duration::from_secs(300);

const PROTOCOL_HEADER: &str = "X-Trail-Protocol-Version";
const MAXIMUM_IDLE_CONNECTIONS: usize = 4;

pub(crate) fn encode_component(value: &str) -> String {
    utf8_percent_encode(value, UNRESERVED).to_string()
}

pub(crate) struct WireRequest<'a> {
    pub operation: &'static str,
    pub method: &'static str,
    pub path: Cow<'a, str>,
    pub query: &'a [(&'a str, Option<&'a str>)],
    pub long: bool,
}

/// An asset or image answered as bytes, with the headers that describe it.
#[derive(Debug, Clone)]
pub struct BinaryResponse {
    pub headers: HeaderMap,
    pub body: Vec<u8>,
    pub no_content: bool,
}

impl BinaryResponse {
    /// A header the contract declares, without the percent-encoding the daemon gives its text. One that does not
    /// decode is empty, so no caller takes it for a value.
    pub fn header(&self, name: &str) -> Option<String> {
        let value = self.headers.get(name)?.to_str().ok()?;
        Some(percent_decode_str(value).decode_utf8().map(Cow::into_owned).unwrap_or_default())
    }

    pub fn content_type(&self) -> Option<&str> {
        self.headers.get("content-type").and_then(|value| value.to_str().ok())
    }
}

type Sender = SendRequest<Full<Bytes>>;

/// Idle keep-alive connections, shared by every wire of one client. A request takes one for itself,
/// so a long operation never delays another request, and gives it back once the answer is read.
#[derive(Default)]
pub struct ConnectionPool {
    idle: Mutex<Vec<(String, Sender)>>,
}

impl ConnectionPool {
    fn take(&self, host: &str) -> Option<Sender> {
        let mut idle = self.idle.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        idle.retain(|(_, sender)| !sender.is_closed());
        let index = idle.iter().rposition(|(owner, _)| owner == host)?;
        Some(idle.remove(index).1)
    }

    fn give_back(&self, host: &str, sender: Sender) {
        let mut idle = self.idle.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if idle.len() < MAXIMUM_IDLE_CONNECTIONS && !sender.is_closed() {
            idle.push((host.to_owned(), sender));
        }
    }
}

/// Why no answer arrived.
pub(super) enum Transport {
    TimedOut,
    /// The request never left: nothing of it reached the daemon.
    Unsent(String),
    Failed(String),
}

/// The REST client of one endpoint. Its operations are generated from the contract.
#[derive(Clone)]
pub struct DaemonWire {
    endpoint: DaemonEndpoint,
    pool: Arc<ConnectionPool>,
    clock: SharedClock,
    /// Replaces the budget of every operation.
    timeout: Option<Duration>,
}

impl DaemonWire {
    pub fn new(endpoint: DaemonEndpoint) -> Self {
        Self::with_pool(endpoint, Arc::new(ConnectionPool::default()))
    }

    pub fn with_pool(endpoint: DaemonEndpoint, pool: Arc<ConnectionPool>) -> Self {
        Self { endpoint, pool, clock: ContinuousRuntimeClock::shared(), timeout: None }
    }

    #[must_use]
    pub fn with_timeout(mut self, timeout: Duration) -> Self {
        self.timeout = Some(timeout);
        self
    }

    #[must_use]
    pub fn with_clock(mut self, clock: SharedClock) -> Self {
        self.clock = clock;
        self
    }

    pub fn endpoint(&self) -> &DaemonEndpoint {
        &self.endpoint
    }

    pub(super) async fn json<B: Serialize, T: DeserializeOwned>(
        &self,
        request: WireRequest<'_>,
        body: Option<&B>,
    ) -> TrailClientResult<T> {
        let response = self.send(request, body).await?;
        self.require_protocol(&response.headers)?;
        self.require_success(&response)?;
        self.require_metadata(&response.body)?;
        serde_json::from_slice(&response.body).map_err(|error| {
            LOG.debug("The daemon response could not be decoded.", &[("cause", LogValue::private(error.to_string()))]);
            unreachable_daemon()
        })
    }

    pub(super) async fn binary<B: Serialize>(
        &self,
        request: WireRequest<'_>,
        body: Option<&B>,
    ) -> TrailClientResult<BinaryResponse> {
        let response = self.send(request, body).await?;
        self.require_protocol(&response.headers)?;
        self.require_success(&response)?;
        Ok(BinaryResponse { headers: response.headers, body: response.body.into(), no_content: false })
    }

    /// A binary answer that may have no body: `204` still carries the headers that say whose it is.
    pub(super) async fn optional_binary<B: Serialize>(
        &self,
        request: WireRequest<'_>,
        body: Option<&B>,
    ) -> TrailClientResult<BinaryResponse> {
        let response = self.send(request, body).await?;
        if response.status != StatusCode::NO_CONTENT || response.headers.contains_key(PROTOCOL_HEADER) {
            self.require_protocol(&response.headers)?;
        }
        self.require_success(&response)?;
        let no_content = response.status == StatusCode::NO_CONTENT;
        Ok(BinaryResponse { headers: response.headers, body: response.body.into(), no_content })
    }

    pub(super) async fn empty<B: Serialize>(
        &self,
        request: WireRequest<'_>,
        body: Option<&B>,
    ) -> TrailClientResult<()> {
        let response = self.send(request, body).await?;
        if response.headers.contains_key(PROTOCOL_HEADER) {
            self.require_protocol(&response.headers)?;
        }
        self.require_success(&response)
    }

    async fn send<B: Serialize>(&self, request: WireRequest<'_>, body: Option<&B>) -> TrailClientResult<Answer> {
        let body = match body {
            Some(body) => Some(serde_json::to_vec(body).map_err(|error| {
                TrailClientError::new(
                    TrailClientErrorCode::InvalidArgument,
                    format!("The request could not be encoded: {error}"),
                )
            })?),
            None => None,
        };
        let budget = self.timeout.unwrap_or(match request.operation {
            // Leave room for the answer after the Windows emulator's ten-minute cold boot.
            "startDevice" if cfg!(windows) => Duration::from_secs(660),
            // A server may take minutes to open a session on a device it provides.
            "startDevice" | "restartDevice" => LONG_REQUEST_TIMEOUT,
            _ if request.long => LONG_REQUEST_TIMEOUT,
            _ => REQUEST_TIMEOUT,
        });
        let export_id = (request.operation == "exportCapture").then(|| body.as_deref().and_then(export_id));
        let outcome = tokio::select! {
            biased;
            outcome = self.exchange(&request, body.map(Bytes::from)) => outcome,
            () = self.clock.sleep_for(budget) => Err(Transport::TimedOut),
        };
        outcome.map_err(|failure| {
            if let Transport::Unsent(cause) | Transport::Failed(cause) = &failure {
                LOG.debug(
                    "The daemon could not be reached.",
                    &[("operation", LogValue::public(request.operation)), ("cause", LogValue::private(cause))],
                );
            }
            match (failure, export_id) {
                // The transport may stop waiting while the daemon is still writing the export.
                (Transport::TimedOut, Some(export_id)) => {
                    let error = TrailClientError::new(
                        TrailClientErrorCode::Timeout,
                        "Timed out waiting for the export to finish.",
                    )
                    .detail("reason", "capture_export_timeout");
                    match export_id {
                        Some(export_id) => error.detail("exportId", export_id),
                        None => error,
                    }
                }
                _ => unreachable_daemon(),
            }
        })
    }

    pub(super) async fn exchange(&self, request: &WireRequest<'_>, body: Option<Bytes>) -> Result<Answer, Transport> {
        let host = self.endpoint.canonical_host.as_str();
        let mut outgoing = self.outgoing(request, body)?;
        // A reused connection the daemon closed meanwhile hands the request back unsent: only then
        // is sending it again safe.
        let (sender, response) = loop {
            let (mut sender, reused) = match self.pool.take(host) {
                Some(sender) => (sender, true),
                None => (connect(host).await?, false),
            };
            if let Err(error) = sender.ready().await {
                if reused {
                    continue;
                }
                return Err(Transport::Unsent(error.to_string()));
            }
            match sender.try_send_request(outgoing).await {
                Ok(response) => break (sender, response),
                Err(mut failed) => match failed.take_message() {
                    Some(unsent) if reused => outgoing = unsent,
                    Some(_) => return Err(Transport::Unsent(failed.into_error().to_string())),
                    None => return Err(Transport::Failed(failed.into_error().to_string())),
                },
            }
        };
        let answer = read(response).await?;
        self.pool.give_back(host, sender);
        Ok(answer)
    }

    fn outgoing(&self, request: &WireRequest<'_>, body: Option<Bytes>) -> Result<Request<Full<Bytes>>, Transport> {
        let mut target = request.path.clone().into_owned();
        let mut separator = '?';
        for (name, value) in request.query {
            if let Some(value) = value {
                target.push(separator);
                target.push_str(name);
                target.push('=');
                target.push_str(&encode_component(value));
                separator = '&';
            }
        }
        let mut builder = Request::builder()
            .method(request.method)
            .uri(target)
            .header("Host", &self.endpoint.canonical_host)
            .header("Accept", "*/*")
            .header(PROTOCOL_HEADER, self.endpoint.protocol_version.to_string());
        for (name, value) in self.endpoint.identity_headers() {
            builder = builder.header(name, value);
        }
        if request.operation == "shutdownDaemon" {
            builder = builder.header("X-Trail-Shutdown-Intent", "stop");
        }
        if TrailCallConfirmation::is_confirmed() {
            builder = builder.header(TrailCallConfirmation::HEADER_NAME, "true");
        }
        if body.is_some() {
            builder = builder.header("Content-Type", "application/json; charset=utf-8");
        }
        builder.body(Full::new(body.unwrap_or_default())).map_err(|error| Transport::Unsent(error.to_string()))
    }

    fn require_protocol(&self, headers: &HeaderMap) -> TrailClientResult<()> {
        let Some(value) = headers.get(PROTOCOL_HEADER) else {
            return Err(TrailClientError::new(
                TrailClientErrorCode::ProtocolMismatch,
                "The daemon response omitted the protocol version header.",
            ));
        };
        let value = String::from_utf8_lossy(value.as_bytes());
        let requested = self.endpoint.protocol_version;
        if value.parse::<ProtocolVersion>() == Ok(requested) {
            return Ok(());
        }
        Err(TrailClientError::new(
            TrailClientErrorCode::ProtocolMismatch,
            "The daemon selected an incompatible protocol version.",
        )
        .detail("requested", requested.to_string())
        .detail("received", value.into_owned()))
    }

    fn require_success(&self, answer: &Answer) -> TrailClientResult<()> {
        if answer.status.is_success() {
            return Ok(());
        }
        match serde_json::from_slice::<trail_api::ErrorEnvelope>(&answer.body) {
            Ok(envelope) => Err(envelope.error.into()),
            Err(error) => {
                LOG.debug(
                    "The daemon error response could not be decoded.",
                    &[
                        ("status", LogValue::public(answer.status.as_u16())),
                        ("cause", LogValue::private(error.to_string())),
                    ],
                );
                Err(unreachable_daemon())
            }
        }
    }

    /// A response that carries metadata must say it speaks the requested protocol too.
    fn require_metadata(&self, body: &[u8]) -> TrailClientResult<()> {
        #[derive(serde::Deserialize)]
        struct Body {
            metadata: Option<Metadata>,
        }
        #[derive(serde::Deserialize)]
        struct Metadata {
            #[serde(rename = "protocolVersion")]
            protocol_version: Option<Version>,
        }
        #[derive(serde::Deserialize)]
        struct Version {
            major: u16,
            minor: u16,
        }
        // Anything else in the body is the typed decoder's to judge.
        let Ok(Body { metadata: Some(Metadata { protocol_version: Some(version) }) }) = serde_json::from_slice(body)
        else {
            return Ok(());
        };
        let requested = self.endpoint.protocol_version;
        let received = ProtocolVersion { major: version.major, minor: version.minor };
        if received == requested {
            return Ok(());
        }
        Err(TrailClientError::new(
            TrailClientErrorCode::ProtocolMismatch,
            "The daemon response metadata selected an incompatible protocol version.",
        )
        .detail("requested", requested.to_string())
        .detail("received", received.to_string()))
    }
}

pub(super) struct Answer {
    pub(super) status: StatusCode,
    pub(super) headers: HeaderMap,
    pub(super) body: Bytes,
}

async fn read(response: Response<Incoming>) -> Result<Answer, Transport> {
    let (parts, body) = response.into_parts();
    let body = body.collect().await.map_err(|error| Transport::Failed(error.to_string()))?.to_bytes();
    Ok(Answer { status: parts.status, headers: parts.headers, body })
}

async fn connect(host: &str) -> Result<Sender, Transport> {
    let stream = tokio::net::TcpStream::connect(host).await.map_err(|error| Transport::Unsent(error.to_string()))?;
    if let Err(error) = stream.set_nodelay(true) {
        LOG.debug("TCP_NODELAY was not set.", &[("cause", LogValue::private(error.to_string()))]);
    }
    let (sender, connection) = hyper::client::conn::http1::handshake(TokioIo::new(stream))
        .await
        .map_err(|error| Transport::Unsent(error.to_string()))?;
    tokio::spawn(async move {
        if let Err(error) = connection.await {
            LOG.debug("A daemon connection ended with an error.", &[("cause", LogValue::private(error.to_string()))]);
        }
    });
    Ok(sender)
}

fn export_id(body: &[u8]) -> Option<String> {
    let value: serde_json::Value = serde_json::from_slice(body).ok()?;
    value.get("exportId")?.as_str().map(str::to_owned)
}

pub(crate) fn unreachable_daemon() -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::DaemonUnavailable, "The Trail daemon could not be reached.")
        .retryable(true)
        .cause(TrailClientErrorCode::Internal)
}
