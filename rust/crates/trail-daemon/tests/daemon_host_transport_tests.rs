//! The loopback listener driven over real sockets: routing, the guard, health, the WebSocket
//! channels and an orderly shutdown.
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use serde_json::Value;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::sync::oneshot;
use tokio::task::JoinHandle;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use trail_base::{ContinuousRuntimeClock, DeviceId, DeviceNamespace, TrailResult};
use trail_daemon::boot::DaemonComposition;
use trail_daemon::infrastructure::DaemonBearerToken;
use trail_daemon::transport::{DaemonHostTransport, DaemonHostTransportOptions};
use trail_daemon_application::DaemonApplicationConfiguration;
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_logging::{Area, Logger};
use trail_session::testing::{FakeIdGenerator, FakeRuntimeClock, FakeSessionAdapter};

use crate::support;

const BOOT_ID: &str = "0f9a1c7e-3b5d-4e2a-9c8b-7d6e5f4a3b2c";
const KEY: &str = "dGhlIHNhbXBsZSBub25jZQ==";

struct RunningDaemon {
    port: u16,
    token: String,
    composition: DaemonComposition,
    task: JoinHandle<TrailResult<()>>,
    stopped: oneshot::Receiver<()>,
    _home: tempfile::TempDir,
}

async fn start() -> RunningDaemon {
    let home = tempfile::tempdir().unwrap();
    let composition = support::bare_composition(BOOT_ID, home.path(), ContinuousRuntimeClock::shared()).await;
    start_with(composition, home, None).await
}

/// Serves `composition`; with a `gate`, the listener is announced only once the gate opens.
async fn start_with(
    composition: DaemonComposition,
    home: tempfile::TempDir,
    gate: Option<(oneshot::Sender<u16>, oneshot::Receiver<()>)>,
) -> RunningDaemon {
    let token = DaemonBearerToken::generate().unwrap();
    let (listening, port) = oneshot::channel();
    let (stopped_sender, stopped) = oneshot::channel();
    let options = DaemonHostTransportOptions {
        application: composition.application.clone(),
        operations: composition.operations.clone(),
        observation_channel: composition.observation_channel.clone(),
        token: token.clone(),
        port: 0,
        maximum_web_socket_message_bytes: DaemonHostTransport::DEFAULT_MAXIMUM_WEB_SOCKET_MESSAGE_BYTES,
        logger: Logger::new(Area::Daemon, "transport"),
        clock: ContinuousRuntimeClock::shared(),
        termination_requests: None,
        on_listening: Box::new(move |port| {
            Box::pin(async move {
                if let Some((bound, open)) = gate {
                    bound.send(port).unwrap();
                    open.await.unwrap();
                }
                listening.send(port).unwrap();
                Ok(())
            })
        }),
        on_shutdown_requested: Box::new(move || {
            Box::pin(async move {
                stopped_sender.send(()).unwrap();
            })
        }),
    };
    let task = tokio::spawn(DaemonHostTransport::run(options));
    let port = tokio::time::timeout(Duration::from_secs(10), port).await.unwrap().unwrap();
    assert!(trail_host::OwnPort::contains(port));
    RunningDaemon { port, token: token.raw_value().to_owned(), composition, task, stopped, _home: home }
}

/// A daemon whose Runtime has one started fake device.
async fn start_with_a_device() -> (RunningDaemon, DeviceDescriptor) {
    let home = tempfile::tempdir().unwrap();
    let (composition, device) = device_composition(home.path()).await;
    (start_with(composition, home, None).await, device)
}

async fn device_composition(home: &Path) -> (DaemonComposition, DeviceDescriptor) {
    let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "transport-device").unwrap();
    let mut device =
        DeviceDescriptorInit::new(device_id, "Transport iPhone", "iOS Test", DeviceObservedState::Started, 1);
    device.boot_identity = Some("transport-boot".to_owned());
    let device = DeviceDescriptor::new(device).unwrap();
    let adapter = Arc::new(FakeSessionAdapter::new(vec![device.clone()]));
    let mut configuration = DaemonRuntimeServiceConfiguration::new(BOOT_ID, vec![adapter]);
    configuration.clock = Arc::new(FakeRuntimeClock::new(0));
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    let runtime = DaemonRuntimeService::new(configuration).unwrap();
    let mut configuration =
        DaemonApplicationConfiguration::new(runtime, home.to_path_buf(), home.join("device-frames"));
    configuration.stream_clock = ContinuousRuntimeClock::shared();
    (DaemonComposition::assemble(configuration, Vec::new()).await, device)
}

struct HttpResponse {
    status_line: String,
    headers: Vec<(String, String)>,
    body: String,
}

impl HttpResponse {
    fn header(&self, name: &str) -> Option<&str> {
        self.headers.iter().find(|(key, _)| key.eq_ignore_ascii_case(name)).map(|(_, value)| value.as_str())
    }

    fn json(&self) -> Value {
        serde_json::from_str(&self.body).unwrap()
    }
}

async fn send(port: u16, request: String) -> HttpResponse {
    let mut stream = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
    stream.write_all(request.as_bytes()).await.unwrap();
    let mut raw = Vec::new();
    tokio::time::timeout(Duration::from_secs(10), stream.read_to_end(&mut raw)).await.expect("no response").unwrap();
    let text = String::from_utf8(raw).unwrap();
    let (head, body) = text.split_once("\r\n\r\n").unwrap();
    let mut lines = head.split("\r\n");
    let status_line = lines.next().unwrap().to_owned();
    let headers = lines
        .map(|line| {
            let (name, value) = line.split_once(": ").unwrap();
            (name.to_owned(), value.to_owned())
        })
        .collect();
    HttpResponse { status_line, headers, body: body.to_owned() }
}

fn request(daemon: &RunningDaemon, method: &str, path: &str, extra: &[(&str, &str)]) -> String {
    let mut text = format!(
        "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nAuthorization: Bearer {}\r\nX-Trail-Protocol-Version: 0.12\r\nConnection: close\r\n",
        daemon.port, daemon.token
    );
    for (name, value) in extra {
        text.push_str(&format!("{name}: {value}\r\n"));
    }
    if method == "POST" {
        text.push_str("Content-Length: 0\r\n");
    }
    text.push_str("\r\n");
    text
}

async fn shut_down(daemon: RunningDaemon) {
    let response =
        send(daemon.port, request(&daemon, "POST", "/v0/daemon/shutdown", &[("X-Trail-Shutdown-Intent", "stop")]))
            .await;
    assert_eq!(response.status_line, "HTTP/1.1 202 Accepted");
    tokio::time::timeout(Duration::from_secs(10), daemon.stopped).await.expect("shutdown not requested").unwrap();
    tokio::time::timeout(Duration::from_secs(10), daemon.task).await.expect("listener did not stop").unwrap().unwrap();
}

async fn assert_retirement_deferred(daemon: &RunningDaemon) {
    let response = send(daemon.port, request(daemon, "POST", "/v0/daemon/retire", &[])).await;
    assert_eq!(response.status_line, "HTTP/1.1 503 Service Unavailable");
    let error = &response.json()["error"];
    assert_eq!(error["code"], "daemon_unavailable");
    assert_eq!(error["details"], serde_json::json!([{"key": "reason", "value": "daemon_busy"}]));
    let health = send(daemon.port, request(daemon, "GET", "/v0/health", &[])).await;
    assert_eq!(health.status_line, "HTTP/1.1 200 OK");
    assert_eq!(health.json()["daemonBootId"], BOOT_ID);
}

#[tokio::test]
async fn health_answers_ready_with_the_boot_and_no_adapter() {
    let daemon = start().await;
    let response = send(daemon.port, request(&daemon, "GET", "/v0/health", &[])).await;
    assert_eq!(response.status_line, "HTTP/1.1 200 OK");
    assert_eq!(response.header("Content-Type"), Some("application/json; charset=utf-8"));
    assert_eq!(response.header("X-Trail-Protocol-Version"), Some("0.12"));
    assert_eq!(response.header("Server"), Some("Trail"));
    assert!(response.header("Date").is_some());
    assert!(response.body.starts_with("{\n  \"adapters\" : [\n\n  ],\n  \"daemonBootId\" : \""), "{}", response.body);
    let body = response.json();
    assert_eq!(body["status"], "ready");
    assert_eq!(body["daemonBootId"], BOOT_ID);
    assert_eq!(body["metadata"]["protocolVersion"], serde_json::json!({"major": 0, "minor": 12}));
    assert!(body["metadata"]["correlationId"].as_str().unwrap().starts_with("corr-"));
    shut_down(daemon).await;
}

#[tokio::test]
async fn a_request_outside_the_contract_answers_an_empty_not_found() {
    let daemon = start().await;
    for (method, path) in
        [("GET", "/v0/nothing"), ("HEAD", "/v0/health"), ("POST", "/v0/health"), ("GET", "/"), ("GET", "/v0")]
    {
        let response = send(daemon.port, request(&daemon, method, path, &[])).await;
        assert_eq!(response.status_line, "HTTP/1.1 404 Not Found", "{method} {path}");
        assert_eq!(response.body, "");
        assert_eq!(response.header("Server"), Some("Trail"));
    }
    let response = send(daemon.port, request(&daemon, "GET", "//v0//health/", &[])).await;
    assert_eq!(response.status_line, "HTTP/1.1 200 OK");
    shut_down(daemon).await;
}

#[tokio::test]
async fn the_guard_refuses_before_any_handler_runs() {
    let daemon = start().await;
    let unauthenticated = format!(
        "GET /v0/health HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nX-Trail-Protocol-Version: 0.12\r\nConnection: close\r\n\r\n",
        daemon.port
    );
    let response = send(daemon.port, unauthenticated).await;
    assert_eq!(response.status_line, "HTTP/1.1 401 Unauthorized");
    assert_eq!(response.header("Content-Type"), Some("application/json"));
    let body = response.json();
    assert_eq!(body["ok"], false);
    assert_eq!(body["error"]["code"], "unauthenticated");
    assert_eq!(body["error"]["message"], "Authentication is required.");
    assert!(!response.body.contains('\n'));

    let wrong_host = request(&daemon, "GET", "/v0/health", &[]).replace("127.0.0.1:", "localhost:");
    let response = send(daemon.port, wrong_host).await;
    assert_eq!(response.status_line, "HTTP/1.1 403 Forbidden");
    assert_eq!(response.json()["error"]["message"], "The request is not allowed.");

    let response = send(daemon.port, request(&daemon, "GET", "/v0/health", &[("Origin", "http://example.com")])).await;
    assert_eq!(response.status_line, "HTTP/1.1 403 Forbidden");

    let missing_version = request(&daemon, "GET", "/v0/health", &[]).replace("X-Trail-Protocol-Version: 0.12\r\n", "");
    let response = send(daemon.port, missing_version).await;
    assert_eq!(response.status_line, "HTTP/1.1 400 Bad Request");
    assert_eq!(
        response.json()["error"]["details"],
        serde_json::json!([{"key": "field", "value": "X-Trail-Protocol-Version"}])
    );

    let other_version = request(&daemon, "GET", "/v0/health", &[])
        .replace("X-Trail-Protocol-Version: 0.12", "X-Trail-Protocol-Version: 1.0");
    let response = send(daemon.port, other_version).await;
    assert_eq!(response.status_line, "HTTP/1.1 426 Upgrade Required");
    assert_eq!(response.header("X-Trail-Protocol-Version"), Some("0.12"));
    assert_eq!(response.json()["error"]["code"], "protocol_mismatch");
    shut_down(daemon).await;
}

#[tokio::test]
async fn a_major_mismatch_and_a_malformed_protocol_version_use_the_stable_error_envelope() {
    let daemon = start().await;
    let versioned = |version: &str| {
        format!(
            "GET /v0/health HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nAuthorization: Bearer {}\r\nX-Trail-Protocol-Version: {version}\r\nConnection: close\r\n\r\n",
            daemon.port, daemon.token
        )
    };
    let mismatch = send(daemon.port, versioned("2.0")).await;
    assert_eq!(mismatch.status_line, "HTTP/1.1 426 Upgrade Required");
    assert_eq!(mismatch.header("X-Trail-Protocol-Version"), Some("0.12"));
    let envelope = mismatch.json();
    assert_eq!(envelope["ok"], false);
    assert_eq!(envelope["error"]["code"], "protocol_mismatch");
    assert!(envelope["error"]["correlationId"].as_str().unwrap().starts_with("corr-"));

    let malformed = send(daemon.port, versioned("one")).await;
    assert_eq!(malformed.status_line, "HTTP/1.1 400 Bad Request");
    assert_eq!(malformed.json()["error"]["code"], "invalid_argument");
    shut_down(daemon).await;
}

#[tokio::test]
async fn the_simulator_profile_is_unavailable_on_a_daemon_that_drives_no_simulator() {
    let daemon = start().await;
    let response = send(daemon.port, request(&daemon, "POST", "/v0/simulator-profile-catalogs", &[])).await;
    assert_eq!(response.status_line, "HTTP/1.1 503 Service Unavailable");
    assert_eq!(response.header("Content-Type"), Some("application/json; charset=utf-8"));
    let body = response.json();
    assert_eq!(body["error"]["code"], "capability_unavailable");
    assert_eq!(body["error"]["message"], "Simulator profiles are an iOS Simulator capability of this host.");
    assert_eq!(body["error"]["details"], serde_json::json!([{"key": "reason", "value": "ios_simulator_only"}]));
    assert_eq!(body["error"]["retryable"], false);
    shut_down(daemon).await;
}

#[tokio::test]
async fn the_accept_header_is_honoured_as_the_contract_runtime_does() {
    let daemon = start().await;
    let response =
        send(daemon.port, request(&daemon, "GET", "/v0/health", &[("Accept", "application/*, text/html;q=0.5")])).await;
    assert_eq!(response.status_line, "HTTP/1.1 200 OK");
    let response = send(daemon.port, request(&daemon, "GET", "/v0/health", &[("Accept", "text/html")])).await;
    assert_eq!(response.status_line, "HTTP/1.1 500 Internal Server Error");
    assert_eq!(response.json()["error"]["message"], "The daemon could not process the request.");
    let response = send(daemon.port, request(&daemon, "GET", "/v0/health", &[("Accept", "text")])).await;
    assert_eq!(response.status_line, "HTTP/1.1 400 Bad Request");
    assert_eq!(response.json()["error"]["message"], "The request did not match the Trail protocol.");
    shut_down(daemon).await;
}

async fn next_json<S>(socket: &mut S, step: &str) -> Value
where
    S: futures_util::Stream<Item = Result<Message, tokio_tungstenite::tungstenite::Error>> + Unpin,
{
    let message = tokio::time::timeout(Duration::from_secs(10), socket.next())
        .await
        .unwrap_or_else(|_| panic!("no message for {step}"))
        .unwrap()
        .unwrap();
    serde_json::from_str(message.to_text().unwrap()).unwrap()
}

fn web_socket_request(
    daemon: &RunningDaemon,
    path: &str,
) -> tokio_tungstenite::tungstenite::handshake::client::Request {
    let mut request = format!("ws://127.0.0.1:{}{path}", daemon.port).into_client_request().unwrap();
    let headers = request.headers_mut();
    headers.insert("Authorization", format!("Bearer {}", daemon.token).parse().unwrap());
    headers.insert("X-Trail-Protocol-Version", "0.12".parse().unwrap());
    request
}

#[tokio::test]
async fn the_observation_channel_welcomes_answers_and_ends_on_a_protocol_error() {
    let daemon = start().await;
    let stream = TcpStream::connect(("127.0.0.1", daemon.port)).await.unwrap();
    let (mut socket, response) =
        tokio_tungstenite::client_async(web_socket_request(&daemon, "/v0/observations"), stream).await.unwrap();
    assert_eq!(response.status(), 101);
    assert_eq!(response.headers()["X-Trail-Protocol-Version"], "0.12");
    assert!(response.headers().get("Server").is_none());

    let welcome = next_json(&mut socket, "welcome").await;
    let registry = &daemon.composition.observation_channel.registry;
    let topics: Vec<Value> = registry
        .all()
        .iter()
        .map(|topic| serde_json::json!({"name": topic.name, "class": topic.topic_class.as_str(), "scope": topic.scope.as_str()}))
        .collect();
    assert_eq!(
        welcome,
        serde_json::json!({
            "type": "observe.welcome",
            "version": {"major": 0, "minor": 12},
            "daemonBootId": BOOT_ID,
            "topics": topics,
            "limits": {"maximumSubscriptions": 1024, "maximumMessageBytes": 1_048_576, "maximumServerMessageBytes": 16_777_216},
        })
    );

    socket.send(Message::text(r#"{"type":"observe.ping","id":"p1"}"#)).await.unwrap();
    let pong = next_json(&mut socket, "pong").await;
    assert_eq!(pong, serde_json::json!({"type": "observe.pong", "id": "p1"}));

    socket.send(Message::text(r#"{"type":"observe.subscribe","id":"s1","topic":"nonsense"}"#)).await.unwrap();
    let refused = next_json(&mut socket, "unknown topic").await;
    assert_eq!(refused["type"], "observe.unsubscribed");
    assert_eq!(refused["id"], "s1");
    assert_eq!(refused["reason"], "error");
    assert_eq!(refused["error"]["message"], "The observation topic is unknown.");
    assert_eq!(refused["error"]["correlationId"], "s1");

    socket.send(Message::text("not json")).await.unwrap();
    let failure = next_json(&mut socket, "protocol error").await;
    assert_eq!(failure["type"], "observe.error");
    assert!(failure.get("id").is_none());
    assert_eq!(failure["error"]["code"], "protocol_mismatch");
    assert_eq!(failure["error"]["details"], serde_json::json!([{"key": "field", "value": "message"}]));
    assert!(failure["error"]["correlationId"].as_str().unwrap().starts_with("observations-ws-"));
    match tokio::time::timeout(Duration::from_secs(10), socket.next()).await.expect("no close").unwrap().unwrap() {
        Message::Close(Some(frame)) => assert_eq!(u16::from(frame.code), 1000),
        other => panic!("expected a close, got {other:?}"),
    }
    drop(socket);
    shut_down(daemon).await;
}

fn upgrade_request(daemon: &RunningDaemon, path: &str, extra: &[(&str, &str)]) -> String {
    let mut text = format!(
        "GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nAuthorization: Bearer {}\r\nX-Trail-Protocol-Version: 0.12\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Key: {KEY}\r\nSec-WebSocket-Version: 13\r\n",
        daemon.port, daemon.token
    );
    for (name, value) in extra {
        text.push_str(&format!("{name}: {value}\r\n"));
    }
    text.push_str("\r\n");
    text
}

/// An HTTP response head, through its blank line.
async fn read_head(stream: &mut TcpStream) -> String {
    let mut head = Vec::new();
    while !head.ends_with(b"\r\n\r\n") {
        head.push(tokio::time::timeout(Duration::from_secs(10), stream.read_u8()).await.expect("no head").unwrap());
    }
    String::from_utf8(head).unwrap()
}

/// What is left on the socket once the daemon closes it.
async fn rest_of(stream: &mut TcpStream) -> Vec<u8> {
    let mut rest = Vec::new();
    tokio::time::timeout(Duration::from_secs(10), stream.read_to_end(&mut rest))
        .await
        .expect("the socket stayed open")
        .unwrap();
    rest
}

/// A WebSocket opened by hand, after its `101`.
async fn raw_web_socket(daemon: &RunningDaemon, path: &str) -> TcpStream {
    let mut stream = TcpStream::connect(("127.0.0.1", daemon.port)).await.unwrap();
    stream.write_all(upgrade_request(daemon, path, &[]).as_bytes()).await.unwrap();
    let head = read_head(&mut stream).await;
    assert!(head.starts_with("HTTP/1.1 101 Switching Protocols\r\n"), "{head}");
    assert!(!head.to_ascii_lowercase().contains("\r\nserver:"), "{head}");
    stream
}

/// A final frame as a client sends it: masked.
fn client_frame(first: u8, payload: &[u8]) -> Vec<u8> {
    let key = [0x9b, 0x21, 0x4c, 0x07];
    let mut frame = vec![first];
    match payload.len() {
        length @ 0..=125 => frame.push(0x80 | u8::try_from(length).unwrap()),
        length @ 126..=0xFFFF => {
            frame.push(0x80 | 126);
            frame.extend_from_slice(&u16::try_from(length).unwrap().to_be_bytes());
        }
        length => {
            frame.push(0x80 | 127);
            frame.extend_from_slice(&u64::try_from(length).unwrap().to_be_bytes());
        }
    }
    frame.extend_from_slice(&key);
    frame.extend(payload.iter().enumerate().map(|(index, byte)| byte ^ key[index % 4]));
    frame
}

/// The next frame the daemon writes, as its first byte and payload; `None` once the socket ends.
async fn server_frame(stream: &mut TcpStream) -> Option<(u8, Vec<u8>)> {
    let mut head = [0u8; 2];
    match tokio::time::timeout(Duration::from_secs(10), stream.read_exact(&mut head)).await.expect("no frame") {
        Ok(_) => {}
        Err(error) if error.kind() == std::io::ErrorKind::UnexpectedEof => return None,
        Err(error) => panic!("{error}"),
    }
    let length = match head[1] {
        126 => usize::from(stream.read_u16().await.unwrap()),
        127 => usize::try_from(stream.read_u64().await.unwrap()).unwrap(),
        short => usize::from(short),
    };
    let mut payload = vec![0; length];
    stream.read_exact(&mut payload).await.unwrap();
    Some((head[0], payload))
}

fn close_payload(code: u16) -> Vec<u8> {
    code.to_be_bytes().to_vec()
}

#[tokio::test]
async fn a_declined_upgrade_answers_400_and_closes() {
    let daemon = start().await;
    let other_version = upgrade_request(&daemon, "/v0/observations", &[]).replace("Version: 0.12", "Version: 0.2");
    let declined = [
        upgrade_request(&daemon, "/v0/observations", &[])
            .replace(&format!("Authorization: Bearer {}\r\n", daemon.token), ""),
        other_version,
        upgrade_request(&daemon, "/v0/session-holds", &[("Origin", "http://example.com")]),
        upgrade_request(&daemon, "/v0/nothing", &[]),
        upgrade_request(&daemon, "/v0/observations", &[]).replace("GET ", "POST "),
    ];
    for request in declined {
        let mut stream = TcpStream::connect(("127.0.0.1", daemon.port)).await.unwrap();
        stream.write_all(request.as_bytes()).await.unwrap();
        let answer = String::from_utf8(rest_of(&mut stream).await).unwrap();
        let without_date: String = answer.split_inclusive("\r\n").filter(|line| !line.starts_with("Date: ")).collect();
        assert_eq!(
            without_date, "HTTP/1.1 400 Bad Request\r\nConnection: close\r\nContent-Length: 0\r\n\r\n",
            "{request}"
        );
    }

    shut_down(daemon).await;
}

#[tokio::test]
async fn an_upgrade_on_a_later_request_is_sent_to_a_connection_of_its_own() {
    let daemon = start().await;
    let mut stream = TcpStream::connect(("127.0.0.1", daemon.port)).await.unwrap();
    let health = request(&daemon, "GET", "/v0/health", &[]).replace("Connection: close\r\n", "");
    stream.write_all(health.as_bytes()).await.unwrap();
    let head = read_head(&mut stream).await;
    assert!(head.starts_with("HTTP/1.1 200 OK\r\n"), "{head}");
    let length: usize =
        head.split("\r\n").find_map(|line| line.strip_prefix("Content-Length: ")).unwrap().parse().unwrap();
    let mut body = vec![0; length];
    stream.read_exact(&mut body).await.unwrap();

    stream.write_all(upgrade_request(&daemon, "/v0/observations?replay=1", &[]).as_bytes()).await.unwrap();
    let answer = String::from_utf8(rest_of(&mut stream).await).unwrap();
    let without_date: String = answer.split_inclusive("\r\n").filter(|line| !line.starts_with("Date: ")).collect();
    assert_eq!(
        without_date,
        "HTTP/1.1 307 Temporary Redirect\r\nConnection: close\r\nLocation: /v0/observations?replay=1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"
    );
    shut_down(daemon).await;
}

#[tokio::test]
async fn the_first_host_field_names_the_authority() {
    let daemon = start().await;
    let host = format!("Host: 127.0.0.1:{}\r\n", daemon.port);
    let twice = request(&daemon, "GET", "/v0/health", &[]).replace(&host, &format!("{host}Host: example.com\r\n"));
    assert_eq!(send(daemon.port, twice).await.status_line, "HTTP/1.1 200 OK");
    let other_first =
        request(&daemon, "GET", "/v0/health", &[]).replace(&host, &format!("Host: example.com\r\n{host}"));
    assert_eq!(send(daemon.port, other_first).await.status_line, "HTTP/1.1 403 Forbidden");
    shut_down(daemon).await;
}

#[tokio::test]
async fn query_items_read_as_the_contract_runtime_reads_them() {
    let daemon = start().await;
    let status = |path: &str| send(daemon.port, request(&daemon, "GET", path, &[]));
    // A required item is read up to its first value; an unported operation then answers 503.
    assert_eq!(
        status("/v0/platform-setup-licenses/apache-2.0?platform=ios&junk").await.status_line,
        "HTTP/1.1 503 Service Unavailable"
    );
    assert_eq!(
        status("/v0/platform-setup-licenses/apache-2.0?junk&platform=ios").await.status_line,
        "HTTP/1.1 400 Bad Request"
    );
    assert_eq!(status("/v0/platform-setup-licenses/apache-2.0").await.status_line, "HTTP/1.1 400 Bad Request");
    // An optional item reads the whole query.
    assert_eq!(status("/v0/remote-access?approver=true&junk").await.status_line, "HTTP/1.1 400 Bad Request");
    assert_eq!(status("/v0/remote-access?approver=true").await.status_line, "HTTP/1.1 503 Service Unavailable");
    assert_eq!(status("/v0/remote-access").await.status_line, "HTTP/1.1 503 Service Unavailable");
    shut_down(daemon).await;
}

#[tokio::test]
async fn nothing_is_served_before_the_listener_is_announced() {
    let home = tempfile::tempdir().unwrap();
    let composition = support::bare_composition(BOOT_ID, home.path(), ContinuousRuntimeClock::shared()).await;
    let (bound, bound_port) = oneshot::channel();
    let (open, gate) = oneshot::channel();
    let daemon = tokio::spawn(start_with(composition, home, Some((bound, gate))));
    let port = tokio::time::timeout(Duration::from_secs(10), bound_port).await.unwrap().unwrap();
    let mut stream = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
    stream
        .write_all(format!("GET /v0/health HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n").as_bytes())
        .await
        .unwrap();
    let mut byte = [0u8; 1];
    assert!(tokio::time::timeout(Duration::from_millis(300), stream.read(&mut byte)).await.is_err(), "answered early");
    open.send(()).unwrap();
    let answer = String::from_utf8(rest_of(&mut stream).await).unwrap();
    assert!(answer.starts_with("HTTP/1.1 401 Unauthorized\r\n"), "{answer}");
    let daemon = daemon.await.unwrap();
    shut_down(daemon).await;
}

#[tokio::test]
async fn the_clients_close_is_answered_with_1000_or_1002() {
    let daemon = start().await;
    let mut going_away = close_payload(1001);
    going_away.extend_from_slice(b"bye");
    for (close, answer) in [(going_away, 1000), (close_payload(1005), 1002), (Vec::new(), 1000)] {
        let mut socket = raw_web_socket(&daemon, "/v0/observations").await;
        assert_eq!(server_frame(&mut socket).await.unwrap().0, 0x81, "welcome");
        socket.write_all(&client_frame(0x88, &close)).await.unwrap();
        assert_eq!(server_frame(&mut socket).await, Some((0x88, close_payload(answer))));
        assert!(rest_of(&mut socket).await.is_empty());
    }
    let mut socket = raw_web_socket(&daemon, "/v0/session-holds").await;
    socket.write_all(&client_frame(0x88, &close_payload(1000))).await.unwrap();
    assert_eq!(server_frame(&mut socket).await, Some((0x88, close_payload(1000))));
    assert!(rest_of(&mut socket).await.is_empty());
    shut_down(daemon).await;
}

#[tokio::test]
async fn a_frame_over_the_limit_fails_the_connection_with_1009() {
    let daemon = start().await;
    let mut socket = raw_web_socket(&daemon, "/v0/observations").await;
    assert_eq!(server_frame(&mut socket).await.unwrap().0, 0x81, "welcome");
    let limit = u64::try_from(DaemonHostTransport::DEFAULT_MAXIMUM_WEB_SOCKET_MESSAGE_BYTES).unwrap();
    let mut header = vec![0x81, 0x80 | 127];
    header.extend_from_slice(&(limit + 1).to_be_bytes());
    header.extend_from_slice(&[1, 2, 3, 4]);
    socket.write_all(&header).await.unwrap();
    assert_eq!(server_frame(&mut socket).await, Some((0x88, close_payload(1009))));
    assert!(rest_of(&mut socket).await.is_empty());
    shut_down(daemon).await;
}

#[tokio::test]
async fn a_reserved_opcode_gets_a_1002_close_and_the_daemon_waits_for_the_clients() {
    let daemon = start().await;
    let mut socket = raw_web_socket(&daemon, "/v0/observations").await;
    assert_eq!(server_frame(&mut socket).await.unwrap().0, 0x81, "welcome");
    socket.write_all(&client_frame(0x83, b"?")).await.unwrap();
    assert_eq!(server_frame(&mut socket).await, Some((0x88, close_payload(1002))));
    socket.write_all(&client_frame(0x88, &close_payload(1002))).await.unwrap();
    assert!(rest_of(&mut socket).await.is_empty());
    shut_down(daemon).await;
}

#[tokio::test]
async fn the_listener_stops_at_once_and_ends_open_sockets_without_a_close_frame() {
    let daemon = start().await;
    let mut socket = raw_web_socket(&daemon, "/v0/observations").await;
    assert_eq!(server_frame(&mut socket).await.unwrap().0, 0x81, "welcome");
    let mut waiting = TcpStream::connect(("127.0.0.1", daemon.port)).await.unwrap();
    let body_never_sent_whole = request(&daemon, "POST", "/v0/quit-settings-changes", &[("Expect", "100-continue")])
        .replace("Content-Length: 0", "Content-Type: application/json\r\nContent-Length: 100");
    waiting.write_all(body_never_sent_whole.as_bytes()).await.unwrap();
    assert!(read_head(&mut waiting).await.starts_with("HTTP/1.1 100 Continue\r\n"));
    waiting.write_all(b"{\"quit\":").await.unwrap();
    assert_retirement_deferred(&daemon).await;

    let started = std::time::Instant::now();
    shut_down(daemon).await;
    assert!(started.elapsed() < Duration::from_secs(5), "the stop waited {:?}", started.elapsed());
    while let Some((first, _)) = server_frame(&mut socket).await {
        assert_ne!(first & 0x0F, 0x08, "a close frame went out");
    }
    assert!(rest_of(&mut waiting).await.is_empty(), "the request was answered");
}

#[tokio::test]
async fn a_session_hold_acquires_over_a_socket_and_its_lease_ends_with_the_connection() {
    let (daemon, device) = start_with_a_device().await;
    let refcount = |daemon: &RunningDaemon| {
        daemon
            .composition
            .application
            .session_snapshots()
            .unwrap()
            .iter()
            .map(|session| session.refcount)
            .sum::<usize>()
    };
    let stream = TcpStream::connect(("127.0.0.1", daemon.port)).await.unwrap();
    let (mut socket, response) =
        tokio_tungstenite::client_async(web_socket_request(&daemon, "/v0/session-holds"), stream).await.unwrap();
    assert_eq!(response.status(), 101);
    assert_eq!(response.headers()["X-Trail-Protocol-Version"], "0.12");
    let acquire = serde_json::json!({
        "type": "session.acquire",
        "requestId": "request-acquire",
        "deviceId": device.device_id.as_str(),
        "clientKind": "test",
        "clientInstanceId": "transport-tests",
    });
    socket.send(Message::text(acquire.to_string())).await.unwrap();
    let acquired = next_json(&mut socket, "acquired").await;
    assert_eq!(acquired["type"], "session.acquired");
    assert_eq!(acquired["correlationId"], "request-acquire");
    assert_eq!(acquired["session"]["refcount"], 1);
    assert_eq!(refcount(&daemon), 1);
    assert_retirement_deferred(&daemon).await;
    assert_eq!(refcount(&daemon), 1);

    socket.close(None).await.unwrap();
    match tokio::time::timeout(Duration::from_secs(10), socket.next()).await.expect("no close").unwrap().unwrap() {
        Message::Close(Some(frame)) => assert_eq!(u16::from(frame.code), 1000),
        other => panic!("expected a close, got {other:?}"),
    }
    tokio::time::timeout(Duration::from_secs(10), async {
        while refcount(&daemon) != 0 {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("the lease outlived its connection");
    shut_down(daemon).await;
}

#[tokio::test]
async fn shutdown_answers_first_then_drains_and_stops_the_listener() {
    assert_accepted_and_stopped(start().await, "/v0/daemon/shutdown").await;
}

#[tokio::test]
async fn a_legacy_shutdown_cannot_interrupt_work_and_only_an_explicit_stop_can() {
    let daemon = start().await;
    let _permit = daemon.composition.application.admit_work().unwrap();
    let shutdown = "/v0/daemon/shutdown";
    let intent = ("X-Trail-Shutdown-Intent", "stop");
    for (path, header) in
        [(shutdown, None), (shutdown, Some(("Trail-Confirm", "true"))), ("/v0/daemon/retire", Some(intent))]
    {
        let response = send(daemon.port, request(&daemon, "POST", path, header.as_slice())).await;
        assert_eq!(response.status_line, "HTTP/1.1 503 Service Unavailable");
        assert_eq!(response.json()["error"]["details"][0]["value"], "daemon_busy");
    }
    let ambiguous = send(daemon.port, request(&daemon, "POST", shutdown, &[intent, intent])).await;
    assert_ne!(ambiguous.status_line, "HTTP/1.1 202 Accepted");
    shut_down(daemon).await;
}

#[tokio::test]
async fn retirement_rejects_an_unauthorized_or_unanswerable_request_before_draining() {
    let daemon = start().await;
    let path = "/v0/daemon/retire";
    let anonymous =
        request(&daemon, "POST", path, &[]).replace(&format!("Authorization: Bearer {}\r\n", daemon.token), "");
    assert_eq!(send(daemon.port, anonymous).await.status_line, "HTTP/1.1 401 Unauthorized");
    let mismatch = request(&daemon, "POST", path, &[("Accept", "text/plain")]);
    assert_eq!(send(daemon.port, mismatch).await.status_line, "HTTP/1.1 500 Internal Server Error");
    let permit = daemon.composition.application.admit_work().unwrap();
    assert_retirement_deferred(&daemon).await;
    drop(permit);
    assert_accepted_and_stopped(daemon, path).await;
}

#[tokio::test]
async fn a_passive_observation_connection_does_not_prevent_replacement() {
    let daemon = start().await;
    let mut socket = raw_web_socket(&daemon, "/v0/observations").await;
    assert_eq!(server_frame(&mut socket).await.unwrap().0, 0x81, "welcome");
    assert_accepted_and_stopped(daemon, "/v0/daemon/retire").await;
    assert!(rest_of(&mut socket).await.is_empty());
}

async fn assert_accepted_and_stopped(daemon: RunningDaemon, path: &str) {
    let response = send(daemon.port, request(&daemon, "POST", path, &[])).await;
    assert_eq!(response.status_line, "HTTP/1.1 202 Accepted");
    let body = response.json();
    assert_eq!(body["accepted"], true);
    assert_eq!(body["daemonBootId"], BOOT_ID);
    tokio::time::timeout(Duration::from_secs(10), daemon.stopped).await.unwrap().unwrap();
    tokio::time::timeout(Duration::from_secs(10), daemon.task).await.unwrap().unwrap().unwrap();
    assert!(TcpStream::connect(("127.0.0.1", daemon.port)).await.is_err());
    tokio::time::timeout(Duration::from_secs(10), daemon.composition.application.wait_until_shutdown_finished())
        .await
        .unwrap();
}
