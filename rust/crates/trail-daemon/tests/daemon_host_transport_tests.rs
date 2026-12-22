//! The loopback listener driven over real sockets: routing, the guard, health, the observation
//! channel and an orderly shutdown.

use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use serde_json::Value;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::sync::oneshot;
use tokio::task::JoinHandle;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use trail_base::{ContinuousRuntimeClock, TrailResult};
use trail_daemon::boot::DaemonComposition;
use trail_daemon::infrastructure::DaemonBearerToken;
use trail_daemon::transport::{DaemonHostTransport, DaemonHostTransportOptions};
use trail_logging::{Area, Logger};

mod support;

const BOOT_ID: &str = "0f9a1c7e-3b5d-4e2a-9c8b-7d6e5f4a3b2c";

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
    RunningDaemon { port, token: token.raw_value().to_owned(), composition, task, stopped, _home: home }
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
        "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nAuthorization: Bearer {}\r\nX-Trail-Protocol-Version: 0.5\r\nConnection: close\r\n",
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
    let response = send(daemon.port, request(&daemon, "POST", "/v0/daemon/shutdown", &[])).await;
    assert_eq!(response.status_line, "HTTP/1.1 202 Accepted");
    tokio::time::timeout(Duration::from_secs(10), daemon.stopped).await.expect("shutdown not requested").unwrap();
    tokio::time::timeout(Duration::from_secs(10), daemon.task).await.expect("listener did not stop").unwrap().unwrap();
}

#[tokio::test]
async fn health_answers_ready_with_the_boot_and_no_adapter() {
    let daemon = start().await;
    let response = send(daemon.port, request(&daemon, "GET", "/v0/health", &[])).await;
    assert_eq!(response.status_line, "HTTP/1.1 200 OK");
    assert_eq!(response.header("Content-Type"), Some("application/json; charset=utf-8"));
    assert_eq!(response.header("X-Trail-Protocol-Version"), Some("0.5"));
    assert_eq!(response.header("Server"), Some("Trail"));
    assert!(response.header("Date").is_some());
    assert!(response.body.starts_with("{\n  \"adapters\" : [\n\n  ],\n  \"daemonBootId\" : \""), "{}", response.body);
    let body = response.json();
    assert_eq!(body["status"], "ready");
    assert_eq!(body["daemonBootId"], BOOT_ID);
    assert_eq!(body["metadata"]["protocolVersion"], serde_json::json!({"major": 0, "minor": 5}));
    assert!(body["metadata"]["correlationId"].as_str().unwrap().starts_with("corr-"));
    shut_down(daemon).await;
}

#[tokio::test]
async fn a_request_outside_the_contract_answers_an_empty_not_found() {
    let daemon = start().await;
    for (method, path) in [("GET", "/v0/nothing"), ("HEAD", "/v0/health"), ("POST", "/v0/health"), ("GET", "/"), ("GET", "/v0")] {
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
        "GET /v0/health HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nX-Trail-Protocol-Version: 0.5\r\nConnection: close\r\n\r\n",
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

    let missing_version = request(&daemon, "GET", "/v0/health", &[]).replace("X-Trail-Protocol-Version: 0.5\r\n", "");
    let response = send(daemon.port, missing_version).await;
    assert_eq!(response.status_line, "HTTP/1.1 400 Bad Request");
    assert_eq!(response.json()["error"]["details"], serde_json::json!([{"key": "field", "value": "X-Trail-Protocol-Version"}]));

    let other_version =
        request(&daemon, "GET", "/v0/health", &[]).replace("X-Trail-Protocol-Version: 0.5", "X-Trail-Protocol-Version: 1.0");
    let response = send(daemon.port, other_version).await;
    assert_eq!(response.status_line, "HTTP/1.1 426 Upgrade Required");
    assert_eq!(response.header("X-Trail-Protocol-Version"), Some("0.5"));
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
    assert_eq!(mismatch.header("X-Trail-Protocol-Version"), Some("0.5"));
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
async fn an_operation_the_daemon_does_not_serve_answers_capability_unavailable() {
    let daemon = start().await;
    let response = send(daemon.port, request(&daemon, "GET", "/v0/remote-access", &[])).await;
    assert_eq!(response.status_line, "HTTP/1.1 503 Service Unavailable");
    assert_eq!(response.header("Content-Type"), Some("application/json; charset=utf-8"));
    let body = response.json();
    assert_eq!(body["error"]["code"], "capability_unavailable");
    assert_eq!(
        body["error"]["details"],
        serde_json::json!([{"key": "reason", "value": "not_ported"}, {"key": "operation", "value": "getRemoteAccess"}])
    );
    assert_eq!(body["error"]["retryable"], false);
    shut_down(daemon).await;
}

#[tokio::test]
async fn the_accept_header_is_honoured_as_the_contract_runtime_does() {
    let daemon = start().await;
    let response = send(daemon.port, request(&daemon, "GET", "/v0/health", &[("Accept", "application/*, text/html;q=0.5")])).await;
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

fn web_socket_request(daemon: &RunningDaemon, path: &str) -> tokio_tungstenite::tungstenite::handshake::client::Request {
    let mut request = format!("ws://127.0.0.1:{}{path}", daemon.port).into_client_request().unwrap();
    let headers = request.headers_mut();
    headers.insert("Authorization", format!("Bearer {}", daemon.token).parse().unwrap());
    headers.insert("X-Trail-Protocol-Version", "0.5".parse().unwrap());
    request
}

#[tokio::test]
async fn the_observation_channel_welcomes_answers_and_ends_on_a_protocol_error() {
    let daemon = start().await;
    let stream = TcpStream::connect(("127.0.0.1", daemon.port)).await.unwrap();
    let (mut socket, response) =
        tokio_tungstenite::client_async(web_socket_request(&daemon, "/v0/observations"), stream).await.unwrap();
    assert_eq!(response.status(), 101);
    assert_eq!(response.headers()["X-Trail-Protocol-Version"], "0.5");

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
            "version": {"major": 0, "minor": 5},
            "daemonBootId": BOOT_ID,
            "topics": topics,
            "limits": {"maximumSubscriptions": 64, "maximumMessageBytes": 1_048_576, "maximumServerMessageBytes": 16_777_216},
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

#[tokio::test]
async fn a_refused_upgrade_is_served_as_plain_http_and_an_unserved_channel_is_unavailable() {
    let daemon = start().await;
    let stream = TcpStream::connect(("127.0.0.1", daemon.port)).await.unwrap();
    let mut unauthenticated = web_socket_request(&daemon, "/v0/observations");
    unauthenticated.headers_mut().remove("Authorization");
    let refused = tokio_tungstenite::client_async(unauthenticated, stream).await.unwrap_err();
    match refused {
        tokio_tungstenite::tungstenite::Error::Http(response) => assert_eq!(response.status(), 404),
        other => panic!("expected an HTTP answer, got {other:?}"),
    }

    let mut other_protocol = web_socket_request(&daemon, "/v0/observations");
    other_protocol.headers_mut().insert("X-Trail-Protocol-Version", "0.2".parse().unwrap());
    let mut with_origin = web_socket_request(&daemon, "/v0/observations");
    with_origin.headers_mut().insert("Origin", "http://example.com".parse().unwrap());
    for refused_request in [other_protocol, with_origin] {
        let stream = TcpStream::connect(("127.0.0.1", daemon.port)).await.unwrap();
        match tokio_tungstenite::client_async(refused_request, stream).await.unwrap_err() {
            tokio_tungstenite::tungstenite::Error::Http(response) => assert_eq!(response.status(), 404),
            other => panic!("expected an HTTP answer, got {other:?}"),
        }
    }

    let stream = TcpStream::connect(("127.0.0.1", daemon.port)).await.unwrap();
    let unserved = tokio_tungstenite::client_async(web_socket_request(&daemon, "/v0/session-holds"), stream).await.unwrap_err();
    match unserved {
        tokio_tungstenite::tungstenite::Error::Http(response) => {
            assert_eq!(response.status(), 503);
            let body: Value = serde_json::from_slice(response.body().as_deref().unwrap()).unwrap();
            assert_eq!(body["error"]["details"][1], serde_json::json!({"key": "operation", "value": "sessionHolds"}));
        }
        other => panic!("expected an HTTP answer, got {other:?}"),
    }
    shut_down(daemon).await;
}

#[tokio::test]
async fn shutdown_answers_first_then_drains_and_stops_the_listener() {
    let daemon = start().await;
    let response = send(daemon.port, request(&daemon, "POST", "/v0/daemon/shutdown", &[])).await;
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
