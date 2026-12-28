//! `/v0/screen-streams` over real sockets: the upgrade's checks, the order of what the daemon
//! writes, and how the stream's Session is let go however the connection ends.

use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use futures_util::{SinkExt, StreamExt};
use hyper::body::Bytes;
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::sync::{Notify, mpsc, oneshot};
use tokio::task::JoinHandle;
use tokio_tungstenite::WebSocketStream;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::handshake::client::Request;
use tokio_tungstenite::tungstenite::protocol::CloseFrame;
use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;
use tokio_tungstenite::tungstenite::{Error as SocketError, Message};
use trail_api::ProtocolVersion;
use trail_base::{ContinuousRuntimeClock, DeviceId, DeviceNamespace, TrailResult};
use trail_daemon::boot::DaemonComposition;
use trail_daemon::infrastructure::DaemonBearerToken;
use trail_daemon::transport::{DaemonHostTransport, DaemonHostTransportOptions, DaemonTerminationRequest};
use trail_daemon::wire::ScreenStreamWireCodec;
use trail_daemon_application::{DaemonApplicationConfiguration, DaemonLifecyclePhase};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_logging::{Area, Logger};
use trail_runtime::{
    DevicePhysicalOrientation, InputAction, InputActionRequest, InputCompletionPolicy, InputResolution,
    InputResolutionMethod, NormalizedPoint, PhysicalInputAction, PlatformActionResult, PlatformScreenshot,
    ScreenGeometry, ScreenPixelSize, ScreenRect, ScreenStreamEpoch, SessionClientKind, SessionOwnerRequest,
};
use trail_session::testing::{
    FakeIdGenerator, FakeInputFixture, FakeOutputFixture, FakeRuntimeClock, FakeSessionAdapter, FakeSessionStage,
};
use trail_stream::{
    EncodedScreenChunk, PlatformScreenStreamSubscription, ScreenStreamChunkKind, ScreenStreamCodec, ScreenStreamEvent,
    ScreenStreamFormat, ScreenStreamTerminal,
};

const BOOT_ID: &str = "6c1d2e3f-4a5b-4c6d-8e7f-90a1b2c3d4e5";
const WAIT: Duration = Duration::from_secs(10);

type Socket = WebSocketStream<TcpStream>;

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

#[derive(Default)]
struct RouteState {
    events: VecDeque<ScreenStreamEvent>,
    cancelled: bool,
    cancel_count: usize,
}

/// A stream whose events come from the test, one `push` at a time after the ones it starts with.
struct RouteSubscription {
    state: Mutex<RouteState>,
    changed: Notify,
}

impl RouteSubscription {
    fn new(events: Vec<ScreenStreamEvent>) -> Arc<Self> {
        Arc::new(Self {
            state: Mutex::new(RouteState { events: events.into(), ..RouteState::default() }),
            changed: Notify::new(),
        })
    }

    fn cancel_count(&self) -> usize {
        lock(&self.state).cancel_count
    }

    fn push(&self, event: ScreenStreamEvent) {
        {
            let mut state = lock(&self.state);
            if state.cancelled {
                return;
            }
            state.events.push_back(event);
        }
        self.changed.notify_waiters();
    }

    async fn wait_until_cancelled(&self) {
        let waiting = async {
            loop {
                let changed = self.changed.notified();
                if lock(&self.state).cancelled {
                    return;
                }
                changed.await;
            }
        };
        tokio::time::timeout(WAIT, waiting).await.expect("the stream was never cancelled");
    }
}

#[async_trait]
impl PlatformScreenStreamSubscription for RouteSubscription {
    async fn next(&self) -> Result<Option<ScreenStreamEvent>, ScreenStreamTerminal> {
        loop {
            let changed = self.changed.notified();
            {
                let mut state = lock(&self.state);
                if state.cancelled {
                    return Ok(None);
                }
                if let Some(event) = state.events.pop_front() {
                    return Ok(Some(event));
                }
            }
            changed.await;
        }
    }

    fn request_keyframe(&self) {}

    fn cancel(&self) {
        {
            let mut state = lock(&self.state);
            if state.cancelled {
                return;
            }
            state.cancelled = true;
            state.cancel_count += 1;
        }
        self.changed.notify_waiters();
    }

    fn codec(&self) -> ScreenStreamCodec {
        ScreenStreamCodec::H264
    }
}

struct Fixture {
    device: DeviceDescriptor,
    adapter: Arc<FakeSessionAdapter>,
    composition: DaemonComposition,
    subscription: Arc<RouteSubscription>,
    _home: tempfile::TempDir,
}

fn geometry() -> ScreenGeometry {
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, 100.0, 200.0).unwrap(),
        Some(ScreenPixelSize::new(200, 400).unwrap()),
        2.0,
        Some(DevicePhysicalOrientation::Portrait),
        None,
        None,
    )
    .unwrap()
}

async fn fixture(subscription: Arc<RouteSubscription>) -> Fixture {
    let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "route-device").unwrap();
    let mut init = DeviceDescriptorInit::new(device_id, "Route iPhone", "iOS Test", DeviceObservedState::Started, 1);
    init.boot_identity = Some("route-boot".to_owned());
    let device = DeviceDescriptor::new(init).unwrap();
    let png = vec![137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 200, 0, 0, 1, 144];
    let screenshot = PlatformScreenshot::new(png, geometry(), "a".repeat(64)).unwrap();
    let mut output = FakeOutputFixture::new(geometry(), screenshot, HashMap::new());
    output.screen_stream_subscription = Some(subscription.clone());
    let mut resolution = InputResolution::new(InputResolutionMethod::ExplicitPoint);
    resolution.point = Some(NormalizedPoint::new(0.5, 0.5).unwrap());
    resolution.geometry = Some(geometry());
    let input = FakeInputFixture::with_result(PlatformActionResult {
        resolution: Some(resolution),
        resolution_nanoseconds: 10,
        dispatch_nanoseconds: 20,
        touches: Vec::new(),
    });
    let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
        "fake-ios-simulator",
        DeviceNamespace::IosSimulator,
        vec![device.clone()],
        Some(output),
        Some(input),
        None,
    ));
    let clock = Arc::new(FakeRuntimeClock::new(1_000));
    let mut configuration = DaemonRuntimeServiceConfiguration::new(BOOT_ID, vec![adapter.clone()]);
    configuration.clock = clock.clone();
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    let runtime = DaemonRuntimeService::new(configuration).unwrap();
    let home = tempfile::tempdir().unwrap();
    let mut configuration =
        DaemonApplicationConfiguration::new(runtime, home.path().to_path_buf(), home.path().join("device-frames"));
    configuration.stream_clock = clock;
    let composition = DaemonComposition::assemble(configuration, Vec::new()).await;
    Fixture { device, adapter, composition, subscription, _home: home }
}

struct RunningDaemon {
    port: u16,
    token: String,
    task: JoinHandle<TrailResult<()>>,
    terminate: mpsc::UnboundedSender<DaemonTerminationRequest>,
    shutdown_reported: Arc<AtomicBool>,
}

async fn start(fixture: &Fixture, maximum_web_socket_message_bytes: i64) -> RunningDaemon {
    let token = DaemonBearerToken::generate().unwrap();
    let (listening, port) = oneshot::channel();
    let (terminate, termination_requests) = mpsc::unbounded_channel();
    let shutdown_reported = Arc::new(AtomicBool::new(false));
    let reported = shutdown_reported.clone();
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
        on_shutdown_requested: Box::new(move || {
            Box::pin(async move {
                reported.store(true, Ordering::SeqCst);
            })
        }),
    };
    let task = tokio::spawn(DaemonHostTransport::run(options));
    let port = tokio::time::timeout(WAIT, port).await.expect("the route test host did not listen").unwrap();
    RunningDaemon { port, token: token.raw_value().to_owned(), task, terminate, shutdown_reported }
}

async fn start_default(fixture: &Fixture) -> RunningDaemon {
    start(fixture, DaemonHostTransport::DEFAULT_MAXIMUM_WEB_SOCKET_MESSAGE_BYTES).await
}

/// Ends the daemon the way a process signal does, and waits for the listener to return.
async fn stop(daemon: RunningDaemon) {
    daemon.terminate.send(DaemonTerminationRequest { signal: "SIGTERM".to_owned() }).unwrap();
    tokio::time::timeout(WAIT, daemon.task).await.expect("the listener did not stop").unwrap().unwrap();
}

fn upgrade(port: u16, token: Option<&str>, protocol_version: &str, origin: Option<&str>) -> Request {
    let mut request = format!("ws://127.0.0.1:{port}/v0/screen-streams").into_client_request().unwrap();
    let headers = request.headers_mut();
    headers.insert("X-Trail-Protocol-Version", protocol_version.parse().unwrap());
    if let Some(token) = token {
        headers.insert("Authorization", format!("Bearer {token}").parse().unwrap());
    }
    if let Some(origin) = origin {
        headers.insert("Origin", origin.parse().unwrap());
    }
    request
}

fn current_version() -> String {
    ProtocolVersion::CURRENT.to_string()
}

async fn connect(daemon: &RunningDaemon) -> Socket {
    let stream = TcpStream::connect(("127.0.0.1", daemon.port)).await.unwrap();
    let request = upgrade(daemon.port, Some(&daemon.token), &current_version(), None);
    let (socket, response) = tokio_tungstenite::client_async(request, stream).await.unwrap();
    assert_eq!(response.status(), 101);
    socket
}

async fn expect_upgrade_rejected(
    daemon: &RunningDaemon,
    token: Option<&str>,
    protocol_version: &str,
    origin: Option<&str>,
) {
    let stream = TcpStream::connect(("127.0.0.1", daemon.port)).await.unwrap();
    match tokio_tungstenite::client_async(upgrade(daemon.port, token, protocol_version, origin), stream).await {
        Err(SocketError::Http(response)) => assert_eq!(response.status(), 400),
        Err(error) => panic!("expected the upgrade to be refused with 400, got {error}"),
        Ok(_) => panic!("expected the upgrade to be refused"),
    }
}

async fn next_message(socket: &mut Socket) -> Message {
    tokio::time::timeout(WAIT, socket.next()).await.expect("no message").expect("the socket ended").unwrap()
}

fn message_type(message: &Message) -> Option<String> {
    let Message::Text(text) = message else { return None };
    let event: Value = serde_json::from_str(text).ok()?;
    event["type"].as_str().map(str::to_owned)
}

fn open_text(device_id: &str) -> String {
    json!({
        "type": "stream.open",
        "requestId": "route-open",
        "deviceId": device_id,
        "clientKind": "test",
        "clientInstanceId": "route-tests",
    })
    .to_string()
}

fn close_text() -> String {
    json!({"type": "stream.close", "requestId": "route-close"}).to_string()
}

async fn open(socket: &mut Socket, fixture: &Fixture) {
    socket.send(Message::text(open_text(fixture.device.device_id.as_str()))).await.unwrap();
    assert_eq!(message_type(&next_message(socket).await).as_deref(), Some("stream.opened"));
}

async fn going_away(mut socket: Socket) {
    socket.close(Some(CloseFrame { code: CloseCode::Away, reason: "".into() })).await.unwrap();
}

fn chunk(kind: ScreenStreamChunkKind, sequence: u64, payload: &[u8]) -> EncodedScreenChunk {
    EncodedScreenChunk::new(
        kind,
        ScreenStreamCodec::H264,
        ScreenStreamFormat::Avcc,
        ScreenStreamEpoch::new(1).unwrap(),
        sequence,
        1_000,
        geometry(),
        Bytes::copy_from_slice(payload),
    )
    .unwrap()
}

#[tokio::test]
async fn the_route_enforces_the_bearer_the_origin_and_the_protocol() {
    let fixture = fixture(RouteSubscription::new(Vec::new())).await;
    let daemon = start_default(&fixture).await;
    let current = current_version();

    expect_upgrade_rejected(&daemon, None, &current, None).await;
    let origin = format!("http://127.0.0.1:{}", daemon.port);
    expect_upgrade_rejected(&daemon, Some(&daemon.token), &current, Some(&origin)).await;
    expect_upgrade_rejected(&daemon, Some(&daemon.token), "0.2", None).await;
    expect_upgrade_rejected(&daemon, Some(&daemon.token), "2.0", None).await;

    let mut socket = connect(&daemon).await;
    open(&mut socket, &fixture).await;
    going_away(socket).await;
    fixture.subscription.wait_until_cancelled().await;
    stop(daemon).await;
}

#[tokio::test]
async fn the_route_writes_opened_then_the_media_then_the_terminal_text_then_the_close() {
    let configuration = chunk(ScreenStreamChunkKind::Configuration, 1, &[0x01, 0x02]);
    let keyframe = chunk(ScreenStreamChunkKind::Keyframe, 2, &[0x03, 0x04]);
    let subscription = RouteSubscription::new(vec![
        ScreenStreamEvent::Chunk(configuration.clone()),
        ScreenStreamEvent::Chunk(keyframe.clone()),
    ]);
    let fixture = fixture(subscription.clone()).await;
    let daemon = start_default(&fixture).await;
    let mut socket = connect(&daemon).await;
    open(&mut socket, &fixture).await;

    let Message::Binary(binary) = next_message(&mut socket).await else {
        panic!("expected TRS1 binary media after stream.opened");
    };
    assert_eq!(binary.len(), ScreenStreamWireCodec::HEADER_LENGTH + configuration.payload.len());
    let decoded = ScreenStreamWireCodec::decode(&binary).unwrap();
    assert_eq!(decoded.kind, configuration.kind);
    assert_eq!(decoded.codec, configuration.codec);
    assert_eq!(decoded.format, configuration.format);
    assert_eq!(decoded.epoch, configuration.epoch);
    assert_eq!(decoded.sequence, configuration.sequence);
    assert_eq!(decoded.captured_at_monotonic_nanoseconds, configuration.captured_at_monotonic_nanoseconds);
    assert_eq!(decoded.geometry.pixel_size, configuration.geometry.pixel_size);
    assert_eq!(decoded.payload, configuration.payload);

    let Message::Binary(keyframe_binary) = next_message(&mut socket).await else {
        panic!("expected the paired IDR right after its decoder configuration");
    };
    let decoded_keyframe = ScreenStreamWireCodec::decode(&keyframe_binary).unwrap();
    assert_eq!(decoded_keyframe.kind, ScreenStreamChunkKind::Keyframe);
    assert_eq!(decoded_keyframe.epoch, configuration.epoch);
    assert_eq!(decoded_keyframe.sequence, configuration.sequence + 1);
    assert_eq!(decoded_keyframe.payload, keyframe.payload);

    socket.send(Message::text(close_text())).await.unwrap();
    let mut closed_type = None;
    for _ in 0..3 {
        let message = next_message(&mut socket).await;
        if matches!(message, Message::Text(_)) {
            closed_type = message_type(&message);
            break;
        }
    }
    assert_eq!(closed_type.as_deref(), Some("stream.closed"));
    match next_message(&mut socket).await {
        Message::Close(Some(frame)) => assert_eq!(u16::from(frame.code), 1000),
        other => panic!("expected the route to close after its terminal text, got {other:?}"),
    }
    assert_eq!(subscription.cancel_count(), 1);
    stop(daemon).await;
}

#[tokio::test]
async fn the_route_closes_an_oversized_control_with_message_too_large() {
    let fixture = fixture(RouteSubscription::new(Vec::new())).await;
    let daemon = start(&fixture, 512).await;
    let mut socket = connect(&daemon).await;
    open(&mut socket, &fixture).await;

    socket.send(Message::text("x".repeat(513))).await.unwrap();
    loop {
        match next_message(&mut socket).await {
            Message::Close(Some(frame)) => {
                assert_eq!(u16::from(frame.code), 1009);
                break;
            }
            Message::Close(None) => panic!("expected a close carrying 1009"),
            _ => {}
        }
    }
    fixture.subscription.wait_until_cancelled().await;
    stop(daemon).await;
}

/// The peer leaves while its stream's bootstrap waits; with `answered`, the bootstrap goes on only
/// once the daemon has answered the peer's close, so the daemon knows of the leaving first.
async fn release_a_late_bootstrap(answered: bool) {
    let subscription = RouteSubscription::new(Vec::new());
    let fixture = fixture(subscription.clone()).await;
    let stream_barrier = fixture.adapter.barrier(FakeSessionStage::Stream);
    stream_barrier.close();
    let daemon = start_default(&fixture).await;
    let mut socket = connect(&daemon).await;
    socket.send(Message::text(open_text(fixture.device.device_id.as_str()))).await.unwrap();
    stream_barrier.wait_for_arrivals(1).await;

    if answered {
        socket.close(Some(CloseFrame { code: CloseCode::Away, reason: "".into() })).await.unwrap();
        loop {
            match tokio::time::timeout(WAIT, socket.next()).await.expect("the close was not answered") {
                Some(Ok(Message::Close(_))) | None => break,
                Some(Ok(_)) => {}
                Some(Err(error)) => panic!("the socket failed before the close was answered: {error}"),
            }
        }
    } else {
        going_away(socket).await;
    }
    stream_barrier.open();
    subscription.wait_until_cancelled().await;
    assert_eq!(subscription.cancel_count(), 1);
    // The peer leaving releases the stream's owner and keeps the Runtime's warm Session.
    assert_eq!(fixture.adapter.active_session_count(), 1);
    let session = fixture.composition.application.session_snapshots().unwrap().into_iter().next().expect("no Session");
    assert_eq!(session.refcount, 0);
    assert!(session.owners.is_empty());
    stop(daemon).await;
    assert_eq!(fixture.adapter.active_session_count(), 0);
}

#[tokio::test]
async fn the_route_releases_a_late_bootstrap_after_the_peer_leaves() {
    release_a_late_bootstrap(false).await;
}

#[tokio::test]
async fn the_route_releases_a_late_bootstrap_the_daemon_knew_was_left() {
    release_a_late_bootstrap(true).await;
}

#[tokio::test]
async fn a_peer_that_drops_the_connection_while_media_flows_leaves_no_writer_owner_or_session() {
    let subscription = RouteSubscription::new(Vec::new());
    let fixture = fixture(subscription.clone()).await;
    let daemon = start_default(&fixture).await;
    let mut socket = connect(&daemon).await;
    open(&mut socket, &fixture).await;

    // No close frame: the connection just ends.
    drop(socket);
    subscription.push(ScreenStreamEvent::Chunk(chunk(ScreenStreamChunkKind::Keyframe, 1, &[0xab; 4_096])));
    subscription.wait_until_cancelled().await;
    assert_eq!(subscription.cancel_count(), 1);
    assert_eq!(fixture.adapter.active_session_count(), 1);
    stop(daemon).await;
    assert_eq!(fixture.adapter.active_session_count(), 0);
}

/// Requests a conditional or explicit shutdown and answers the response's status line.
async fn request_shutdown(daemon: &RunningDaemon, operation: &str, intent: Option<&str>) -> String {
    let mut stream = TcpStream::connect(("127.0.0.1", daemon.port)).await.unwrap();
    let intent = intent.map(|value| format!("X-Trail-Shutdown-Intent: {value}\r\n")).unwrap_or_default();
    let request = format!(
        "POST /v0/daemon/{operation} HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nAuthorization: Bearer {}\r\nX-Trail-Protocol-Version: {}\r\n{intent}Content-Length: 0\r\nConnection: close\r\n\r\n",
        daemon.port,
        daemon.token,
        current_version()
    );
    stream.write_all(request.as_bytes()).await.unwrap();
    let mut response = Vec::new();
    tokio::time::timeout(WAIT, stream.read_to_end(&mut response)).await.expect("no response").unwrap();
    let response = String::from_utf8(response).unwrap();
    response.lines().next().unwrap_or_default().to_owned()
}

#[tokio::test]
async fn an_authenticated_daemon_shutdown_releases_an_active_route_exactly_once() {
    let subscription = RouteSubscription::new(Vec::new());
    let fixture = fixture(subscription.clone()).await;
    let daemon = start_default(&fixture).await;
    let mut socket = connect(&daemon).await;
    open(&mut socket, &fixture).await;

    for operation in ["retire", "shutdown"] {
        assert_eq!(request_shutdown(&daemon, operation, None).await, "HTTP/1.1 503 Service Unavailable");
        assert_eq!(fixture.composition.application.lifecycle_phase(), DaemonLifecyclePhase::Accepting);
        assert_eq!(subscription.cancel_count(), 0);
    }
    assert_eq!(request_shutdown(&daemon, "shutdown", Some("stop")).await, "HTTP/1.1 202 Accepted");
    subscription.wait_until_cancelled().await;
    assert_eq!(subscription.cancel_count(), 1);
    tokio::time::timeout(WAIT, daemon.task).await.expect("the listener did not stop").unwrap().unwrap();
    assert_eq!(fixture.composition.application.lifecycle_phase(), DaemonLifecyclePhase::Stopped);
    assert_eq!(fixture.adapter.active_session_count(), 0);
    drop(socket);
}

#[tokio::test]
async fn the_route_sends_another_owners_tap_as_stream_touch() {
    let subscription = RouteSubscription::new(Vec::new());
    let fixture = fixture(subscription.clone()).await;
    let daemon = start_default(&fixture).await;
    let mut socket = connect(&daemon).await;
    open(&mut socket, &fixture).await;

    let owner =
        SessionOwnerRequest::new(SessionClientKind::Cli, "route-cli", "input.tap", "route-cli-tap", None).unwrap();
    let tap = InputActionRequest::new(
        "00000000-0000-0000-0000-000000000001",
        InputAction::Physical(PhysicalInputAction::Tap { point: NormalizedPoint::new(0.5, 0.5).unwrap() }),
        InputCompletionPolicy::dispatch(),
        false,
        None,
        false,
    )
    .unwrap();
    fixture.composition.application.perform_input(&fixture.device.device_id, &owner, tap).await.unwrap();
    let mut touch_type = None;
    for _ in 0..4 {
        let message = next_message(&mut socket).await;
        if message_type(&message).as_deref() == Some("stream.touch") {
            touch_type = Some("stream.touch");
            break;
        }
    }
    assert_eq!(touch_type, Some("stream.touch"));
    going_away(socket).await;
    subscription.wait_until_cancelled().await;
    stop(daemon).await;
}

#[tokio::test]
async fn a_process_signal_drains_open_streams_before_the_listener_stops() {
    let subscription = RouteSubscription::new(Vec::new());
    let fixture = fixture(subscription.clone()).await;
    let daemon = start_default(&fixture).await;
    let mut socket = connect(&daemon).await;
    open(&mut socket, &fixture).await;

    daemon.terminate.send(DaemonTerminationRequest { signal: "SIGTERM".to_owned() }).unwrap();
    // The open stream must not hold the daemon alive: the listener returns on its own.
    tokio::time::timeout(WAIT, daemon.task).await.expect("the listener did not stop").unwrap().unwrap();
    assert!(daemon.shutdown_reported.load(Ordering::SeqCst));
    subscription.wait_until_cancelled().await;
    drop(socket);
}
