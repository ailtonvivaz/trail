//! `/v0/network-events` over real sockets: the upgrade's check, what the daemon writes and in which
//! order, the close it ends with, and the stream let go however the connection ends.

use std::sync::Arc;
use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio::net::TcpStream;
use tokio::sync::{mpsc, oneshot};
use tokio::task::JoinHandle;
use tokio_tungstenite::WebSocketStream;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::handshake::client::Request;
use tokio_tungstenite::tungstenite::protocol::CloseFrame;
use tokio_tungstenite::tungstenite::protocol::frame::Frame;
use tokio_tungstenite::tungstenite::protocol::frame::coding::{CloseCode, Data, OpCode};
use tokio_tungstenite::tungstenite::{Error as SocketError, Message};
use trail_api::ProtocolVersion;
use trail_base::{ContinuousRuntimeClock, DeviceId, DeviceNamespace, TrailResult};
use trail_daemon::boot::DaemonComposition;
use trail_daemon::infrastructure::DaemonBearerToken;
use trail_daemon::transport::{DaemonHostTransport, DaemonHostTransportOptions, DaemonTerminationRequest};
use trail_daemon_application::{DaemonApplicationConfiguration, DaemonLifecyclePhase};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_logging::{Area, Logger};
use trail_network::{NetworkEvent, NetworkEventBroker, NetworkEventStreamCloseReason, NetworkHeaders};
use trail_session::testing::{FakeIdGenerator, FakeRuntimeClock, FakeSessionAdapter};

const BOOT_ID: &str = "5c4b3a29-1807-4f6e-9d5c-4b3a29180716";
const WAIT: Duration = Duration::from_secs(10);
const TRAFFIC: &str = "traffic-route";

type Socket = WebSocketStream<TcpStream>;

struct Fixture {
    device: DeviceDescriptor,
    broker: Arc<NetworkEventBroker>,
    composition: DaemonComposition,
    _home: tempfile::TempDir,
}

impl Fixture {
    fn device_id(&self) -> &DeviceId {
        &self.device.device_id
    }

    fn refcount(&self) -> usize {
        self.composition.application.session_snapshots().unwrap().iter().map(|session| session.refcount).sum()
    }

    /// Waits until no Session is leased any more.
    async fn wait_until_released(&self) {
        let waiting = async {
            while self.refcount() > 0 {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        };
        tokio::time::timeout(WAIT, waiting).await.expect("the stream's lease was never let go");
    }
}

async fn fixture() -> Fixture {
    let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "network-route").unwrap();
    let mut init = DeviceDescriptorInit::new(device_id, "Route iPhone", "iOS Test", DeviceObservedState::Started, 1);
    init.boot_identity = Some("route-boot".to_owned());
    let device = DeviceDescriptor::new(init).unwrap();
    let adapter = Arc::new(FakeSessionAdapter::new(vec![device.clone()]));
    let mut configuration = DaemonRuntimeServiceConfiguration::new(BOOT_ID, vec![adapter]);
    configuration.clock = Arc::new(FakeRuntimeClock::new(1_000));
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    let runtime = DaemonRuntimeService::new(configuration).unwrap();
    let home = tempfile::tempdir().unwrap();
    let broker = Arc::new(NetworkEventBroker::new());
    broker.activate(&device.device_id, TRAFFIC).unwrap();
    let mut configuration =
        DaemonApplicationConfiguration::new(runtime, home.path().to_path_buf(), home.path().join("device-frames"));
    configuration.network_event_broker = broker.clone();
    let composition = DaemonComposition::assemble(configuration, Vec::new()).await;
    Fixture { device, broker, composition, _home: home }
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

fn upgrade(daemon: &RunningDaemon, protocol_version: &str) -> Request {
    let mut request = format!("ws://127.0.0.1:{}/v0/network-events", daemon.port).into_client_request().unwrap();
    let headers = request.headers_mut();
    headers.insert("X-Trail-Protocol-Version", protocol_version.parse().unwrap());
    headers.insert("Authorization", format!("Bearer {}", daemon.token).parse().unwrap());
    request
}

async fn connect(daemon: &RunningDaemon) -> Socket {
    let stream = TcpStream::connect(("127.0.0.1", daemon.port)).await.unwrap();
    let current = ProtocolVersion::CURRENT.to_string();
    let (socket, response) = tokio_tungstenite::client_async(upgrade(daemon, &current), stream).await.unwrap();
    assert_eq!(response.status(), 101);
    assert_eq!(response.headers()["X-Trail-Protocol-Version"], current);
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
    json!({
        "type": "network.events.open",
        "requestId": "route-open",
        "deviceId": device_id,
        "trafficId": TRAFFIC,
        "clientKind": "test",
        "clientInstanceId": "route-tests",
    })
    .to_string()
}

async fn open(socket: &mut Socket, fixture: &Fixture) -> Value {
    socket.send(Message::text(open_text(fixture.device_id().as_str()))).await.unwrap();
    let opened = next_event(socket).await;
    assert_eq!(opened["type"], "network.events.opened");
    assert_eq!(opened["correlationId"], "route-open");
    opened
}

fn event(flow_id: &str) -> NetworkEvent {
    let headers = NetworkHeaders::from([("accept".to_owned(), vec!["application/json".to_owned()])]);
    NetworkEvent::request(flow_id, "2026-08-02T12:00:01Z", Some(1), "GET", "https://example.test/a", headers, None)
        .unwrap()
}

#[tokio::test]
async fn a_stream_over_a_socket_carries_events_and_closes_when_asked() {
    let fixture = fixture().await;
    let daemon = start_default(&fixture).await;
    let mut socket = connect(&daemon).await;
    let opened = open(&mut socket, &fixture).await;
    assert_eq!(fixture.refcount(), 1);

    fixture.broker.publish(&event("flow-route"), fixture.device_id(), TRAFFIC).unwrap();
    let Message::Text(text) = next_message(&mut socket).await else { panic!("expected a text event") };
    // A URL goes out with its slashes escaped, as every daemon message writes them.
    assert!(text.contains(r#""url":"https:\/\/example.test\/a""#), "{text}");
    let delivered: Value = serde_json::from_str(&text).unwrap();
    assert_eq!(delivered["type"], "network.events.event");
    assert_eq!(delivered["sequence"], 2);
    assert_eq!(delivered["streamId"], opened["streamId"]);
    assert_eq!(delivered["event"]["url"], "https://example.test/a");

    socket.send(Message::text(r#"{"type":"network.events.close","requestId":"route-close"}"#)).await.unwrap();
    let closed = next_event(&mut socket).await;
    assert_eq!(closed["type"], "network.events.closed");
    assert_eq!(closed["sequence"], 3);
    assert_eq!(closed["reason"], "clientRequest");
    expect_close(&mut socket, 1000).await;
    assert_eq!(fixture.refcount(), 0);
    stop(daemon).await;
}

#[tokio::test]
async fn the_end_of_the_traffic_closes_the_stream_and_the_socket() {
    let fixture = fixture().await;
    let daemon = start_default(&fixture).await;
    let mut socket = connect(&daemon).await;
    open(&mut socket, &fixture).await;

    fixture.broker.close_traffic(fixture.device_id(), TRAFFIC, NetworkEventStreamCloseReason::TrafficStopped);
    let closed = next_event(&mut socket).await;
    assert_eq!(closed["type"], "network.events.closed");
    assert_eq!(closed["reason"], "trafficStopped");
    expect_close(&mut socket, 1000).await;
    fixture.wait_until_released().await;
    stop(daemon).await;
}

#[tokio::test]
async fn the_client_leaving_lets_the_stream_go() {
    let fixture = fixture().await;
    let daemon = start_default(&fixture).await;
    let mut socket = connect(&daemon).await;
    open(&mut socket, &fixture).await;

    socket.close(Some(CloseFrame { code: CloseCode::Away, reason: "".into() })).await.unwrap();
    fixture.wait_until_released().await;
    stop(daemon).await;
}

#[tokio::test]
async fn a_message_the_protocol_refuses_is_answered_and_the_socket_closes_normally() {
    let fixture = fixture().await;
    let daemon = start_default(&fixture).await;
    let mut socket = connect(&daemon).await;

    socket.send(Message::text("not json")).await.unwrap();
    let failed = next_event(&mut socket).await;
    assert_eq!(failed["type"], "network.events.error");
    assert_eq!(failed["error"]["code"], "invalid_argument");
    assert!(failed["correlationId"].as_str().is_some_and(|id| id.starts_with("network-ws-")));
    expect_close(&mut socket, 1000).await;
    stop(daemon).await;
}

#[tokio::test]
async fn an_oversized_frame_closes_the_socket_with_message_too_large_and_lets_the_stream_go() {
    let fixture = fixture().await;
    let daemon = start(&fixture, 512).await;
    let mut socket = connect(&daemon).await;
    open(&mut socket, &fixture).await;

    socket.send(Message::text("x".repeat(513))).await.unwrap();
    expect_close(&mut socket, 1009).await;
    fixture.wait_until_released().await;
    stop(daemon).await;
}

#[tokio::test]
async fn a_message_that_grows_too_large_across_frames_ends_the_stream_with_a_normal_close() {
    let fixture = fixture().await;
    let daemon = start(&fixture, 512).await;
    let mut socket = connect(&daemon).await;
    open(&mut socket, &fixture).await;

    // Each frame fits; the message they make does not. The failure is logged, and the close the
    // client gets is a normal one.
    socket.send(Message::Frame(Frame::message("x".repeat(300), OpCode::Data(Data::Text), false))).await.unwrap();
    socket.send(Message::Frame(Frame::message("y".repeat(300), OpCode::Data(Data::Continue), true))).await.unwrap();
    expect_close(&mut socket, 1000).await;
    fixture.wait_until_released().await;
    stop(daemon).await;
}

#[tokio::test]
async fn a_process_signal_ends_an_open_stream_before_the_listener_returns() {
    let fixture = fixture().await;
    let daemon = start_default(&fixture).await;
    let mut socket = connect(&daemon).await;
    open(&mut socket, &fixture).await;

    stop(daemon).await;
    // The daemon stopped with the stream's traffic forgotten.
    assert_eq!(fixture.composition.application.lifecycle_phase(), DaemonLifecyclePhase::Stopped);
    assert!(fixture.broker.retained(fixture.device_id(), TRAFFIC).is_err());
    drop(socket);
}

#[tokio::test]
async fn an_upgrade_that_speaks_another_protocol_is_refused() {
    let fixture = fixture().await;
    let daemon = start_default(&fixture).await;
    let stream = TcpStream::connect(("127.0.0.1", daemon.port)).await.unwrap();
    match tokio_tungstenite::client_async(upgrade(&daemon, "0.2"), stream).await {
        Err(SocketError::Http(response)) => assert_eq!(response.status(), 400),
        Err(error) => panic!("expected the upgrade to be refused with 400, got {error}"),
        Ok(_) => panic!("expected the upgrade to be refused"),
    }
    stop(daemon).await;
}
