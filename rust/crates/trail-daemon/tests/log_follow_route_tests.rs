//! `/v0/log-follows` over real sockets: the upgrade's check, what the daemon writes and in which
//! order, the close it ends with, and the follow let go however the connection ends.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio::net::TcpStream;
use tokio::sync::{Notify, mpsc, oneshot};
use tokio::task::JoinHandle;
use tokio_tungstenite::WebSocketStream;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::handshake::client::Request;
use tokio_tungstenite::tungstenite::protocol::CloseFrame;
use tokio_tungstenite::tungstenite::protocol::frame::Frame;
use tokio_tungstenite::tungstenite::protocol::frame::coding::{CloseCode, Data, OpCode};
use tokio_tungstenite::tungstenite::{Error as SocketError, Message};
use trail_api::ProtocolVersion;
use trail_base::{
    Buffering, Capabilities, CapabilityRequest, ContinuousRuntimeClock, DeviceId, DeviceNamespace, EventSender,
    TrailResult, event_stream,
};
use trail_daemon::boot::DaemonComposition;
use trail_daemon::infrastructure::DaemonBearerToken;
use trail_daemon::transport::{DaemonHostTransport, DaemonHostTransportOptions, DaemonTerminationRequest};
use trail_daemon_application::DaemonApplicationConfiguration;
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_diagnostics::{
    LogBackfillProviderPayload, LogBackfillRequest, LogEntry, LogFollowProviderEvent, LogFollowProviderSubscription,
    LogFollowRequest, LogSeverity, LogsToolProvider, Subscription,
};
use trail_logging::{Area, Logger};
use trail_session::testing::{FakeIdGenerator, FakeRuntimeClock, FakeSessionAdapter};
use trail_tools::{
    ToolCapabilityAvailability, ToolCapabilityId, ToolCapabilityStatus, ToolOperationAvailability, ToolProvider,
    ToolSessionContext,
};

const BOOT_ID: &str = "3e2d1c0b-9a8f-4e7d-8c6b-5a4f3e2d1c0b";
const WAIT: Duration = Duration::from_secs(10);

type Socket = WebSocketStream<TcpStream>;
type Feed = EventSender<TrailResult<LogFollowProviderEvent>>;

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// The device's log, fed by the test: each follow gets a feed of its own.
#[derive(Default)]
struct LogTools {
    feed: Mutex<Option<Feed>>,
    follows: Arc<Notify>,
    closes: Arc<AtomicUsize>,
    closed: Arc<Notify>,
}

impl LogTools {
    async fn feed(&self) -> Feed {
        let waiting = async {
            loop {
                let opened = self.follows.notified();
                if let Some(feed) = lock(&self.feed).clone() {
                    return feed;
                }
                opened.await;
            }
        };
        tokio::time::timeout(WAIT, waiting).await.expect("no follow was opened")
    }

    fn close_count(&self) -> usize {
        self.closes.load(Ordering::SeqCst)
    }

    async fn wait_until_closed(&self) {
        let waiting = async {
            loop {
                let closed = self.closed.notified();
                if self.close_count() > 0 {
                    return;
                }
                closed.await;
            }
        };
        tokio::time::timeout(WAIT, waiting).await.expect("the follow was never closed");
    }
}

impl Capabilities for LogTools {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn LogsToolProvider<ToolSessionContext>>(|| self.clone());
    }
}

#[async_trait]
impl ToolProvider for LogTools {
    fn provider_id(&self) -> &str {
        "log-follow-tools"
    }

    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosSimulator
    }

    async fn capabilities(&self, _context: &ToolSessionContext) -> TrailResult<Vec<ToolCapabilityAvailability>> {
        let ready = |id: &str| ToolOperationAvailability::new(id, ToolCapabilityStatus::Ready, None);
        Ok(vec![ToolCapabilityAvailability::new(
            ToolCapabilityId::Logs,
            ToolCapabilityStatus::Ready,
            vec![ready("backfill"), ready("follow")],
            None,
        )])
    }
}

#[async_trait]
impl LogsToolProvider<ToolSessionContext> for LogTools {
    fn provider_id(&self) -> &str {
        ToolProvider::provider_id(self)
    }

    async fn read_log_backfill(
        &self,
        _request: &LogBackfillRequest,
        _context: &ToolSessionContext,
    ) -> TrailResult<LogBackfillProviderPayload> {
        Ok(LogBackfillProviderPayload::default())
    }

    async fn follow_logs(
        &self,
        _request: &LogFollowRequest,
        _context: &ToolSessionContext,
    ) -> TrailResult<LogFollowProviderSubscription> {
        let (feed, events) = event_stream(Buffering::Unbounded);
        *lock(&self.feed) = Some(feed.clone());
        self.follows.notify_waiters();
        let closes = self.closes.clone();
        let closed = self.closed.clone();
        Ok(Subscription::new(events, move || {
            let feed = feed.clone();
            let closes = closes.clone();
            let closed = closed.clone();
            async move {
                closes.fetch_add(1, Ordering::SeqCst);
                feed.finish();
                closed.notify_waiters();
            }
        }))
    }
}

struct Fixture {
    device: DeviceDescriptor,
    tools: Arc<LogTools>,
    composition: DaemonComposition,
    _home: tempfile::TempDir,
}

impl Fixture {
    fn refcount(&self) -> usize {
        self.composition.application.session_snapshots().unwrap().iter().map(|session| session.refcount).sum()
    }
}

async fn fixture() -> Fixture {
    let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "route-device").unwrap();
    let mut init = DeviceDescriptorInit::new(device_id, "Route iPhone", "iOS Test", DeviceObservedState::Started, 1);
    init.boot_identity = Some("route-boot".to_owned());
    let device = DeviceDescriptor::new(init).unwrap();
    let adapter = Arc::new(FakeSessionAdapter::new(vec![device.clone()]));
    let tools = Arc::new(LogTools::default());
    let mut configuration = DaemonRuntimeServiceConfiguration::new(BOOT_ID, vec![adapter]);
    configuration.tool_providers = vec![tools.clone()];
    configuration.clock = Arc::new(FakeRuntimeClock::new(1_000));
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    let runtime = DaemonRuntimeService::new(configuration).unwrap();
    let home = tempfile::tempdir().unwrap();
    let configuration =
        DaemonApplicationConfiguration::new(runtime, home.path().to_path_buf(), home.path().join("device-frames"));
    let composition = DaemonComposition::assemble(configuration, Vec::new()).await;
    Fixture { device, tools, composition, _home: home }
}

struct RunningDaemon {
    port: u16,
    token: String,
    task: JoinHandle<TrailResult<()>>,
    terminate: mpsc::UnboundedSender<DaemonTerminationRequest>,
}

async fn start(fixture: &Fixture, maximum_web_socket_message_bytes: i64) -> RunningDaemon {
    let token = DaemonBearerToken::generate().unwrap();
    let (listening, port) = oneshot::channel();
    let (terminate, termination_requests) = mpsc::unbounded_channel();
    let options = DaemonHostTransportOptions {
        application: fixture.composition.application.clone(),
        operations: fixture.composition.operations.clone(),
        observation_channel: fixture.composition.observation_channel.clone(),
        token: token.clone(),
        port: 0,
        maximum_web_socket_message_bytes,
        logger: Logger::new(Area::Daemon, "tests"),
        clock: ContinuousRuntimeClock::shared(),
        termination_requests: Some(termination_requests),
        on_listening: Box::new(move |port| {
            Box::pin(async move {
                listening.send(port).unwrap();
                Ok(())
            })
        }),
        on_shutdown_requested: Box::new(|| Box::pin(async {})),
    };
    let task = tokio::spawn(DaemonHostTransport::run(options));
    let port = tokio::time::timeout(WAIT, port).await.expect("the route test host did not listen").unwrap();
    RunningDaemon { port, token: token.raw_value().to_owned(), task, terminate }
}

async fn start_default(fixture: &Fixture) -> RunningDaemon {
    start(fixture, DaemonHostTransport::DEFAULT_MAXIMUM_WEB_SOCKET_MESSAGE_BYTES).await
}

/// Ends the daemon the way a process signal does, and waits for the listener to return.
async fn stop(daemon: RunningDaemon) {
    daemon.terminate.send(DaemonTerminationRequest { signal: "SIGTERM".to_owned() }).unwrap();
    tokio::time::timeout(WAIT, daemon.task).await.expect("the listener did not stop").unwrap().unwrap();
}

fn upgrade(daemon: &RunningDaemon, token: Option<&str>) -> Request {
    let mut request = format!("ws://127.0.0.1:{}/v0/log-follows", daemon.port).into_client_request().unwrap();
    let headers = request.headers_mut();
    headers.insert("X-Trail-Protocol-Version", ProtocolVersion::CURRENT.to_string().parse().unwrap());
    if let Some(token) = token {
        headers.insert("Authorization", format!("Bearer {token}").parse().unwrap());
    }
    request
}

async fn connect(daemon: &RunningDaemon) -> Socket {
    let stream = TcpStream::connect(("127.0.0.1", daemon.port)).await.unwrap();
    let (socket, response) =
        tokio_tungstenite::client_async(upgrade(daemon, Some(&daemon.token)), stream).await.unwrap();
    assert_eq!(response.status(), 101);
    assert_eq!(response.headers()["X-Trail-Protocol-Version"], ProtocolVersion::CURRENT.to_string());
    socket
}

async fn next_message(socket: &mut Socket) -> Message {
    tokio::time::timeout(WAIT, socket.next()).await.expect("no message").expect("the socket ended").unwrap()
}

async fn next_event(socket: &mut Socket) -> Value {
    match next_message(socket).await {
        Message::Text(text) => serde_json::from_str(&text).unwrap(),
        other => panic!("expected a text event, got {other:?}"),
    }
}

async fn expect_close(socket: &mut Socket, code: u16) {
    loop {
        match next_message(socket).await {
            Message::Close(Some(frame)) => {
                assert_eq!(u16::from(frame.code), code);
                return;
            }
            Message::Close(None) => panic!("expected a close carrying {code}"),
            Message::Text(text) => panic!("expected a close, got {text}"),
            _ => {}
        }
    }
}

fn open_text(device_id: &str) -> String {
    let version = ProtocolVersion::CURRENT;
    json!({
        "version": {"major": version.major, "minor": version.minor},
        "type": "logs.follow",
        "requestId": "route-follow",
        "deviceId": device_id,
        "clientKind": "test",
        "clientInstanceId": "route-tests",
        "scope": "device",
    })
    .to_string()
}

async fn open(socket: &mut Socket, fixture: &Fixture) {
    socket.send(Message::text(open_text(fixture.device.device_id.as_str()))).await.unwrap();
    let opened = next_event(socket).await;
    assert_eq!(opened["type"], "logs.opened");
    assert_eq!(opened["correlationId"], "route-follow");
}

#[tokio::test]
async fn a_follow_over_a_socket_streams_entries_and_closes_when_asked() {
    let fixture = fixture().await;
    let daemon = start_default(&fixture).await;
    let mut socket = connect(&daemon).await;
    open(&mut socket, &fixture).await;
    assert_eq!(fixture.refcount(), 1);

    fixture.tools.feed().await.send(Ok(LogFollowProviderEvent::Entry(LogEntry::new(
        "raw line",
        LogSeverity::Notice,
        "Example App started",
    ))));
    let entry = next_event(&mut socket).await;
    assert_eq!(entry["type"], "logs.entry");
    assert_eq!(entry["sequence"], 2);
    assert_eq!(entry["entry"]["message"], "Example App started");

    socket.send(Message::text(r#"{"type":"logs.close","requestId":"route-close"}"#)).await.unwrap();
    let closed = next_event(&mut socket).await;
    assert_eq!(closed["type"], "logs.closed");
    assert_eq!(closed["reason"], "client_request");
    expect_close(&mut socket, 1000).await;
    assert_eq!(fixture.tools.close_count(), 1);
    assert_eq!(fixture.refcount(), 0);
    stop(daemon).await;
}

#[tokio::test]
async fn the_client_leaving_lets_the_follow_go() {
    let fixture = fixture().await;
    let daemon = start_default(&fixture).await;
    let mut socket = connect(&daemon).await;
    open(&mut socket, &fixture).await;

    socket.close(Some(CloseFrame { code: CloseCode::Away, reason: "".into() })).await.unwrap();
    fixture.tools.wait_until_closed().await;
    assert_eq!(fixture.tools.close_count(), 1);
    assert_eq!(fixture.refcount(), 0);
    stop(daemon).await;
}

#[tokio::test]
async fn a_message_the_protocol_refuses_is_answered_and_the_socket_closes_normally() {
    let fixture = fixture().await;
    let daemon = start_default(&fixture).await;
    let mut socket = connect(&daemon).await;

    socket.send(Message::text("not json")).await.unwrap();
    let failed = next_event(&mut socket).await;
    assert_eq!(failed["type"], "logs.error");
    assert_eq!(failed["error"]["details"], json!([{"key": "field", "value": "message"}]));
    expect_close(&mut socket, 1000).await;
    stop(daemon).await;
}

#[tokio::test]
async fn an_oversized_message_closes_the_socket_with_message_too_large_and_lets_the_follow_go() {
    let fixture = fixture().await;
    let daemon = start(&fixture, 512).await;
    let mut socket = connect(&daemon).await;
    open(&mut socket, &fixture).await;

    socket.send(Message::text("x".repeat(513))).await.unwrap();
    expect_close(&mut socket, 1009).await;
    fixture.tools.wait_until_closed().await;
    assert_eq!(fixture.refcount(), 0);
    stop(daemon).await;
}

#[tokio::test]
async fn a_message_that_grows_too_large_across_frames_ends_the_follow_with_a_normal_close() {
    let fixture = fixture().await;
    let daemon = start(&fixture, 512).await;
    let mut socket = connect(&daemon).await;
    open(&mut socket, &fixture).await;

    // Each frame fits; the message they make does not. The failure is logged, and the close the
    // client gets is a normal one.
    socket.send(Message::Frame(Frame::message("x".repeat(300), OpCode::Data(Data::Text), false))).await.unwrap();
    socket.send(Message::Frame(Frame::message("y".repeat(300), OpCode::Data(Data::Continue), true))).await.unwrap();
    expect_close(&mut socket, 1000).await;
    fixture.tools.wait_until_closed().await;
    assert_eq!(fixture.refcount(), 0);
    stop(daemon).await;
}

#[tokio::test]
async fn a_process_signal_ends_an_open_follow_before_the_listener_returns() {
    let fixture = fixture().await;
    let daemon = start_default(&fixture).await;
    let mut socket = connect(&daemon).await;
    open(&mut socket, &fixture).await;

    stop(daemon).await;
    assert_eq!(fixture.tools.close_count(), 1);
    drop(socket);
}

#[tokio::test]
async fn an_upgrade_without_the_bearer_is_refused() {
    let fixture = fixture().await;
    let daemon = start_default(&fixture).await;
    let stream = TcpStream::connect(("127.0.0.1", daemon.port)).await.unwrap();
    match tokio_tungstenite::client_async(upgrade(&daemon, None), stream).await {
        Err(SocketError::Http(response)) => assert_eq!(response.status(), 400),
        Err(error) => panic!("expected the upgrade to be refused with 400, got {error}"),
        Ok(_) => panic!("expected the upgrade to be refused"),
    }
    stop(daemon).await;
}
