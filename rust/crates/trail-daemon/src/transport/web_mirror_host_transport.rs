//! The web mirror's listener: the mirror page and the operations and channels it uses, on this
//! computer's loopback address, only while a person turned it on. Its policy
//! (`WebMirrorRequestSecurityPolicy`) stands where the other listeners ask for a token or a
//! certificate.

use std::net::Ipv4Addr;
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, PoisonError, Weak};

use async_trait::async_trait;
use hyper::body::Incoming;
use hyper::header::{self, HeaderMap, HeaderName, HeaderValue};
use hyper::{Method, Request, Response, StatusCode};
use percent_encoding::{NON_ALPHANUMERIC, utf8_percent_encode};
use tokio::net::TcpListener;
use tokio::sync::{mpsc, oneshot, watch};
use trail_api::ProtocolVersion;
use trail_base::{OwnedTask, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_application::DaemonApplication;
use trail_daemon_services::{
    DaemonCaptureExportPhase, DaemonCaptureReference, WEB_MIRROR_PORT_IN_USE_REASON, WebMirrorListening,
};
use trail_logging::{Area, LogValue, Logger};

use super::http_daemon_host_transport::{ServerShared, empty_response, serve};
use super::{ContractRouter, DaemonHostTransport, DaemonOperations, DaemonShutdownResponseBarrier};
use crate::infrastructure::WebMirrorRequestSecurityPolicy;
use crate::observations::DaemonObservationChannelContext;
use crate::wire::{
    DaemonRequestGuard, DaemonWireBody, DaemonWireHeaders, DaemonWireResponse, UuidDaemonCorrelationIdGenerator,
    protocol_header,
};

static LOG: Logger = Logger::new(Area::Daemon, "web-mirror");

/// Who the page is to the other clients of a device.
const CLIENT_NAME: HeaderValue = HeaderValue::from_static("Trail%20Web");

/// Nothing from elsewhere runs or loads. An editor's browser panel shows the page inside a frame of
/// its own scheme; no site may.
const CONTENT_SECURITY_POLICY: HeaderValue = HeaderValue::from_static(
    "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' blob: data:; media-src blob:; \
     connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'self' vscode-webview:",
);

struct PageFile {
    path: &'static str,
    content_type: &'static str,
    content: &'static str,
}

macro_rules! page_file {
    ($path:literal, $content_type:literal, $file:expr) => {
        PageFile { path: $path, content_type: $content_type, content: include_str!($file) }
    };
}

/// The page, built into the daemon: it always speaks this daemon's protocol version.
const PAGE: &[PageFile] = &[
    page_file!("/", "text/html; charset=utf-8", "../../web/index.html"),
    page_file!("/style.css", "text/css; charset=utf-8", "../../web/style.css"),
    page_file!("/main.js", "text/javascript; charset=utf-8", "../../web/main.js"),
    page_file!("/text.js", "text/javascript; charset=utf-8", "../../web/text.js"),
    page_file!("/daemon.js", "text/javascript; charset=utf-8", "../../web/daemon.js"),
    page_file!("/devices.js", "text/javascript; charset=utf-8", "../../web/devices.js"),
    page_file!("/motion.js", "text/javascript; charset=utf-8", "../../web/motion.js"),
    page_file!("/icons.js", "text/javascript; charset=utf-8", "../../web/icons.js"),
    page_file!("/stream.js", "text/javascript; charset=utf-8", "../../web/stream.js"),
    page_file!("/video.js", "text/javascript; charset=utf-8", "../../web/video.js"),
    page_file!("/geometry.js", "text/javascript; charset=utf-8", "../../web/geometry.js"),
    page_file!("/shell.js", "text/javascript; charset=utf-8", "../../web/shell.js"),
    page_file!("/input.js", "text/javascript; charset=utf-8", "../../web/input.js"),
    page_file!("/glow.js", "text/javascript; charset=utf-8", "../../web/glow.js"),
    page_file!("/picker.js", "text/javascript; charset=utf-8", "../../web/picker.js"),
    page_file!("/controls.js", "text/javascript; charset=utf-8", "../../web/controls.js"),
    page_file!("/trail-icons.svg", "image/svg+xml", concat!(env!("OUT_DIR"), "/trail-icons.svg")),
];

/// What the web mirror's listener adds to a request and answers by itself.
pub(super) struct WebMirrorServing {
    policy: WebMirrorRequestSecurityPolicy,
    port: u16,
}

impl WebMirrorServing {
    /// Fills in what a browser cannot send on a WebSocket: the page is this daemon's own, so it
    /// speaks its protocol version, and the daemon names the client whatever the request says.
    pub(super) fn complete(headers: &mut HeaderMap) {
        headers.insert(DaemonWireHeaders::PROTOCOL_VERSION, protocol_header(ProtocolVersion::CURRENT));
        headers.insert(DaemonWireHeaders::CLIENT_NAME, CLIENT_NAME);
    }

    /// The page's own files; `None` for a request the contract's routes answer.
    pub(super) fn page(&self, request: &Request<Incoming>) -> Option<DaemonWireResponse> {
        if request.method() != Method::GET && request.method() != Method::HEAD {
            return None;
        }
        let file = PAGE.iter().find(|file| file.path == request.uri().path())?;
        let host = request.headers().get(header::HOST).and_then(|host| host.to_str().ok());
        if !self.policy.is_own_host(host) {
            return Some(self.refuse_host(host));
        }
        let head = request.method() == Method::HEAD;
        let mut response =
            Response::new(if head { DaemonWireBody::empty() } else { DaemonWireBody::from_bytes(file.content) });
        let headers = response.headers_mut();
        headers.insert(header::CONTENT_TYPE, HeaderValue::from_static(file.content_type));
        headers.insert(header::CONTENT_SECURITY_POLICY, CONTENT_SECURITY_POLICY);
        // The next daemon's page takes over at the next load.
        headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-cache"));
        headers.insert(header::REFERRER_POLICY, HeaderValue::from_static("no-referrer"));
        Some(response)
    }

    /// `GET /captures/<capture>/<export>`: the file of an export the page asked for, for the browser
    /// to keep. The export's receipt names the file, never the request, and only the page that chose
    /// the export's UUID knows it.
    pub(super) fn download(
        &self,
        request: &Request<Incoming>,
        application: &DaemonApplication,
    ) -> Option<DaemonWireResponse> {
        let (capture_id, export_id) = request.uri().path().strip_prefix("/captures/")?.split_once('/')?;
        if request.method() != Method::GET && request.method() != Method::HEAD {
            return Some(empty_response(StatusCode::METHOD_NOT_ALLOWED));
        }
        let host = request.headers().get(header::HOST).and_then(|host| host.to_str().ok());
        if !self.policy.is_own_host(host) {
            return Some(empty_response(StatusCode::FORBIDDEN));
        }
        let head = request.method() == Method::HEAD;
        Some(Self::exported(application, capture_id, export_id, head).unwrap_or_else(|error| {
            LOG.debug("Export not downloaded", &[("error.type", LogValue::error_type(&error))]);
            empty_response(StatusCode::NOT_FOUND)
        }))
    }

    fn exported(
        application: &DaemonApplication,
        capture_id: &str,
        export_id: &str,
        head: bool,
    ) -> TrailResult<DaemonWireResponse> {
        let gone = |cause: &str| TrailError::new(TrailErrorCode::InvalidArgument, cause.to_owned());
        let capture = application.read_capture(&DaemonCaptureReference::Id(capture_id.to_owned()))?;
        let export = capture
            .exports
            .unwrap_or_default()
            .into_iter()
            .find(|export| export.export_id == export_id && export.phase == DaemonCaptureExportPhase::Completed)
            .and_then(|export| export.result)
            .ok_or_else(|| gone("The export has no file to download."))?;
        let file = std::fs::File::open(&export.file).map_err(|error| gone(&error.to_string()))?;
        let name = export.file.file_name().unwrap_or_default().to_string_lossy();
        let (kind, plain) = if export.file.extension().is_some_and(|extension| extension == "png") {
            ("image/png", "Trail.png")
        } else {
            ("video/mp4", "Trail.mp4")
        };
        let disposition = format!(
            "attachment; filename=\"{plain}\"; filename*=UTF-8''{}",
            utf8_percent_encode(&name, NON_ALPHANUMERIC)
        );
        let mut response = Response::new(if head {
            DaemonWireBody::empty()
        } else {
            DaemonWireBody::from_file(file.into(), export.byte_count)
        });
        let headers = response.headers_mut();
        headers.insert(header::CONTENT_TYPE, HeaderValue::from_static(kind));
        headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
        headers.insert(
            header::CONTENT_DISPOSITION,
            HeaderValue::from_str(&disposition).map_err(|error| gone(&error.to_string()))?,
        );
        Ok(response)
    }

    /// `localhost` is this computer too, and what people type: it is sent to the address the page's
    /// origin is checked against. Any other name is somebody else's.
    fn refuse_host(&self, host: Option<&str>) -> DaemonWireResponse {
        if host != Some(format!("localhost:{}", self.port).as_str()) {
            return empty_response(StatusCode::FORBIDDEN);
        }
        let mut response = empty_response(StatusCode::TEMPORARY_REDIRECT);
        if let Ok(location) = HeaderValue::from_str(&format!("http://127.0.0.1:{}/", self.port)) {
            response.headers_mut().insert(header::LOCATION, location);
        }
        response
    }

    /// No other site may use an answer, whatever tag asks for it.
    pub(super) fn protect(headers: &mut HeaderMap) {
        headers
            .insert(HeaderName::from_static("cross-origin-resource-policy"), HeaderValue::from_static("same-origin"));
        headers.insert(header::X_CONTENT_TYPE_OPTIONS, HeaderValue::from_static("nosniff"));
    }
}

/// What the listener serves. The application holds the listener, so the listener holds it only
/// while it is on.
struct Attached {
    application: Weak<DaemonApplication>,
    operations: Weak<dyn DaemonOperations>,
    observation_channel: DaemonObservationChannelContext,
}

struct Server {
    _own: trail_host::OwnPort,
    stop: watch::Sender<bool>,
    accepting: OwnedTask<()>,
    connections_closed: mpsc::Receiver<()>,
}

pub struct WebMirrorHostTransport {
    clock: SharedClock,
    attached: OnceLock<Attached>,
    server: Mutex<Option<Server>>,
}

impl WebMirrorHostTransport {
    pub fn new(clock: SharedClock) -> Arc<Self> {
        Arc::new(Self { clock, attached: OnceLock::new(), server: Mutex::default() })
    }

    /// Names what the listener serves. Only the first call counts.
    pub fn attach(
        &self,
        application: &Arc<DaemonApplication>,
        operations: &Arc<dyn DaemonOperations>,
        observation_channel: DaemonObservationChannelContext,
    ) {
        let attached = Attached {
            application: Arc::downgrade(application),
            operations: Arc::downgrade(operations),
            observation_channel,
        };
        if self.attached.set(attached).is_err() {
            LOG.debug("The web mirror already serves an application", &[]);
        }
    }

    fn server(&self) -> MutexGuard<'_, Option<Server>> {
        self.server.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

#[async_trait]
impl WebMirrorListening for WebMirrorHostTransport {
    async fn start(&self, port: u16) -> TrailResult<()> {
        if self.server().is_some() {
            return Ok(());
        }
        let served = self.attached.get().and_then(|attached| {
            Some((
                attached.application.upgrade()?,
                attached.operations.upgrade()?,
                attached.observation_channel.clone(),
            ))
        });
        let Some((application, operations, observation_channel)) = served else {
            return Err(TrailError::new(TrailErrorCode::Internal, "The web mirror has nothing to serve."));
        };
        let bound = TcpListener::bind((Ipv4Addr::LOCALHOST, port)).await;
        let held = bound.and_then(|listener| Ok((listener, trail_host::OwnPort::hold(port)?)));
        let (listener, own) = held.map_err(|error| {
            let failure = TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                format!("The web mirror could not start on port {port}."),
            )
            .retryable(true);
            match error.kind() {
                // Windows answers "denied" for a port it reserved or another program holds alone.
                std::io::ErrorKind::AddrInUse | std::io::ErrorKind::PermissionDenied => {
                    failure.detail("reason", WEB_MIRROR_PORT_IN_USE_REASON)
                }
                _ => {
                    LOG.error("The web mirror could not listen", &[("error", LogValue::error(&error))]);
                    failure
                }
            }
        })?;
        let policy = WebMirrorRequestSecurityPolicy::new(port);
        let topics = WebMirrorRequestSecurityPolicy::OBSERVATION_TOPICS;
        let (stop, stopping) = watch::channel(false);
        let (connections, connections_closed) = mpsc::channel::<()>(1);
        let shared = Arc::new(ServerShared {
            operations,
            application,
            observation_channel: observation_channel
                .restricted(&topics.iter().map(|topic| (*topic).to_owned()).collect()),
            request_guard: Arc::new(DaemonRequestGuard::web_mirror(policy.clone(), LOG)),
            // The policy refuses `shutdownDaemon`, the one operation that registers here.
            barrier: Arc::new(DaemonShutdownResponseBarrier::new(|_| {})),
            router: Arc::new(ContractRouter::standard()),
            maximum_web_socket_message_bytes: usize::try_from(
                DaemonHostTransport::DEFAULT_MAXIMUM_WEB_SOCKET_MESSAGE_BYTES,
            )
            .unwrap_or(usize::MAX),
            correlation_generator: UuidDaemonCorrelationIdGenerator,
            clock: self.clock.clone(),
            listener_stopping: stopping.clone(),
            stopping,
            connections,
            remote: None,
            web_mirror: Some(Arc::new(WebMirrorServing { policy, port })),
        });
        let (announced, accepting) = oneshot::channel();
        // The receiver is moved into the server below.
        let _ = announced.send(());
        let accepting = OwnedTask::spawn(serve(listener, shared, accepting));
        *self.server() = Some(Server { _own: own, stop, accepting, connections_closed });
        LOG.info("The web mirror started", &[("port", LogValue::public(port))]);
        Ok(())
    }

    async fn stop(&self) {
        let Some(mut server) = self.server().take() else { return };
        server.stop.send_replace(true);
        server.accepting.value().await;
        while server.connections_closed.recv().await.is_some() {}
        LOG.info("The web mirror stopped", &[]);
    }

    fn is_listening(&self) -> bool {
        self.server().is_some()
    }
}
