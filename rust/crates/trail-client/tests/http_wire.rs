//! The REST wire against a fake daemon on a loopback port of its own.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::Notify;
use trail_api::{CaptureExportRequest, ProtocolVersion, ScrollRequest, SynchronizationWaitRequest};
use trail_base::testing::FakeRuntimeClock;
use trail_base::{RuntimeClock as _, SharedClock};
use trail_client::lifecycle::{LoadedDaemonState, TrailClientDaemonLifecycle};
use trail_client::wire::{LONG_REQUEST_TIMEOUT, REQUEST_TIMEOUT};
use trail_client::{
    DaemonEndpoint, DaemonStatus, DaemonWire, TrailCallConfirmation, TrailClient, TrailClientConfiguration,
    TrailClientErrorCode as Code, TrailClientResult,
};

enum Reply {
    /// `status`, headers and body, keeping the connection open.
    Keep(u16, Vec<(&'static str, String)>, String),
    /// The same, then the daemon closes the connection without saying so.
    ThenClose(u16, Vec<(&'static str, String)>, String),
    /// No answer at all.
    Silent,
}

#[derive(Debug, Clone)]
struct Received {
    connection: usize,
    head: String,
    body: String,
}

impl Received {
    fn header(&self, name: &str) -> Option<&str> {
        self.head.lines().skip(1).find_map(|line| {
            let (key, value) = line.split_once(':')?;
            key.eq_ignore_ascii_case(name).then(|| value.trim())
        })
    }

    fn line(&self) -> &str {
        self.head.lines().next().unwrap_or_default()
    }
}

#[derive(Default)]
struct Script {
    replies: Mutex<VecDeque<Reply>>,
    received: Mutex<Vec<Received>>,
    /// Signalled after each request is recorded.
    arrived: Notify,
}

struct FakeDaemon {
    host: String,
    script: Arc<Script>,
}

impl FakeDaemon {
    async fn start(replies: impl IntoIterator<Item = Reply>) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let host = listener.local_addr().unwrap().to_string();
        let script = Arc::new(Script { replies: Mutex::new(replies.into_iter().collect()), ..Script::default() });
        let served = script.clone();
        tokio::spawn(async move {
            for connection in 0.. {
                let Ok((stream, _)) = listener.accept().await else { return };
                tokio::spawn(serve(stream, connection, served.clone()));
            }
        });
        Self { host, script }
    }

    fn endpoint(&self) -> DaemonEndpoint {
        self.endpoint_with("secret")
    }

    fn endpoint_with(&self, token: &str) -> DaemonEndpoint {
        DaemonEndpoint {
            base_url: format!("http://{}", self.host),
            canonical_host: self.host.clone(),
            bearer_token: token.to_owned(),
            daemon_boot_id: "boot".to_owned(),
            process_id: 1,
            protocol_version: ProtocolVersion::CURRENT,
            client_name: None,
        }
    }

    fn wire(&self) -> DaemonWire {
        DaemonWire::new(self.endpoint())
    }

    fn received(&self) -> Vec<Received> {
        self.script.received.lock().unwrap().clone()
    }

    async fn wait_for_requests(&self, count: usize) {
        loop {
            // Created before the check, so a request that arrives in between still wakes it.
            let arrived = self.script.arrived.notified();
            if self.script.received.lock().unwrap().len() >= count {
                return;
            }
            arrived.await;
        }
    }
}

async fn serve(mut stream: TcpStream, connection: usize, script: Arc<Script>) {
    let mut buffer = Vec::new();
    loop {
        let (head, body) = loop {
            if let Some(end) = buffer.windows(4).position(|window| window == b"\r\n\r\n") {
                let head = String::from_utf8_lossy(&buffer[..end]).into_owned();
                let length = head
                    .lines()
                    .find_map(|line| line.to_lowercase().strip_prefix("content-length:")?.trim().parse().ok())
                    .unwrap_or(0usize);
                if buffer.len() >= end + 4 + length {
                    let body = String::from_utf8_lossy(&buffer[end + 4..end + 4 + length]).into_owned();
                    buffer.drain(..end + 4 + length);
                    break (head, body);
                }
            }
            let mut chunk = [0; 4096];
            match stream.read(&mut chunk).await {
                Ok(0) | Err(_) => return,
                Ok(count) => buffer.extend_from_slice(&chunk[..count]),
            }
        };
        script.received.lock().unwrap().push(Received { connection, head, body });
        script.arrived.notify_waiters();
        let reply = script.replies.lock().unwrap().pop_front().unwrap_or(Reply::Silent);
        let (status, headers, body, close) = match reply {
            Reply::Keep(status, headers, body) => (status, headers, body, false),
            Reply::ThenClose(status, headers, body) => (status, headers, body, true),
            Reply::Silent => std::future::pending().await,
        };
        let mut response = format!("HTTP/1.1 {status} Status\r\nContent-Length: {}\r\n", body.len());
        for (name, value) in headers {
            response.push_str(&format!("{name}: {value}\r\n"));
        }
        response.push_str("\r\n");
        response.push_str(&body);
        if stream.write_all(response.as_bytes()).await.is_err() || close {
            return;
        }
    }
}

fn protocol() -> Vec<(&'static str, String)> {
    vec![("X-Trail-Protocol-Version", ProtocolVersion::CURRENT.to_string())]
}

fn health_body(version: Value) -> String {
    json!({
        "status": "ready",
        "daemonBootId": "boot",
        "adapters": [],
        "metadata": { "protocolVersion": version, "correlationId": "corr-health" },
    })
    .to_string()
}

fn healthy() -> Reply {
    Reply::Keep(200, protocol(), health_body(json!(ProtocolVersion::CURRENT)))
}

fn refused(status: u16, code: &str) -> Reply {
    let body = json!({
        "ok": false,
        "error": {
            "code": code,
            "message": "More than one started device is eligible; select one explicitly.",
            "retryable": false,
            "correlationId": "corr-refused",
            "details": [{ "key": "candidate", "value": "ios-simulator:one" }],
            "causes": [],
        },
    });
    Reply::Keep(status, protocol(), body.to_string())
}

#[tokio::test]
async fn a_request_carries_the_protocol_and_credential_and_no_name_or_confirmation_by_default() {
    let daemon = FakeDaemon::start([healthy()]).await;
    assert_eq!(daemon.wire().get_health().await.unwrap().daemon_boot_id, "boot");

    let request = &daemon.received()[0];
    assert_eq!(request.line(), "GET /v0/health HTTP/1.1");
    assert_eq!(request.header("Host"), Some(daemon.host.as_str()));
    assert_eq!(request.header("Authorization"), Some("Bearer secret"));
    assert_eq!(request.header("X-Trail-Protocol-Version"), Some(ProtocolVersion::CURRENT.to_string().as_str()));
    assert_eq!(request.header("X-Trail-Client-Name"), None);
    assert_eq!(request.header("Trail-Confirm"), None);
}

#[tokio::test]
async fn the_client_name_travels_and_confirmation_only_inside_its_scope() {
    let daemon = FakeDaemon::start([healthy(), healthy(), healthy(), healthy()]).await;
    let wire = DaemonWire::new(daemon.endpoint().naming(Some("Claude Code".to_owned())));
    wire.get_health().await.unwrap();
    TrailCallConfirmation::confirmed(true, wire.get_health()).await.unwrap();
    TrailCallConfirmation::confirmed(false, wire.get_health()).await.unwrap();
    wire.get_health().await.unwrap();

    let received = daemon.received();
    assert_eq!(received[0].header("X-Trail-Client-Name"), Some("Claude%20Code"));
    let confirmations: Vec<_> = received.iter().map(|request| request.header("Trail-Confirm")).collect();
    assert_eq!(confirmations, [None, Some("true"), None, None]);
}

#[tokio::test]
async fn an_empty_token_sends_no_credential() {
    let daemon = FakeDaemon::start([healthy()]).await;
    DaemonWire::new(daemon.endpoint_with("")).get_health().await.unwrap();
    assert_eq!(daemon.received()[0].header("Authorization"), None);
}

#[tokio::test]
async fn an_answer_must_name_the_requested_protocol_in_header_and_metadata() {
    let current = health_body(json!(ProtocolVersion::CURRENT));
    let other = vec![("X-Trail-Protocol-Version", "9.9".to_owned())];
    let daemon = FakeDaemon::start([
        Reply::Keep(200, Vec::new(), current.clone()),
        Reply::Keep(200, other, current),
        Reply::Keep(200, protocol(), health_body(json!({ "major": 9, "minor": 9 }))),
    ])
    .await;
    let wire = daemon.wire();

    let missing = wire.get_health().await.unwrap_err();
    assert_eq!(missing.code, Code::ProtocolMismatch);
    assert_eq!(missing.message, "The daemon response omitted the protocol version header.");

    for message in [
        "The daemon selected an incompatible protocol version.",
        "The daemon response metadata selected an incompatible protocol version.",
    ] {
        let mismatch = wire.get_health().await.unwrap_err();
        assert_eq!(mismatch.code, Code::ProtocolMismatch);
        assert_eq!(mismatch.message, message);
        assert_eq!(mismatch.detail_value("requested"), Some(ProtocolVersion::CURRENT.to_string().as_str()));
        assert_eq!(mismatch.detail_value("received"), Some("9.9"));
    }
}

#[tokio::test]
async fn an_error_envelope_keeps_the_daemons_error_and_anything_else_reads_as_unreachable() {
    let daemon = FakeDaemon::start([
        refused(409, "device_ambiguous"),
        Reply::Keep(500, protocol(), "not an envelope".to_owned()),
    ])
    .await;
    let wire = daemon.wire();

    let refused = wire.get_health().await.unwrap_err();
    assert_eq!(refused.code, Code::DeviceAmbiguous);
    assert_eq!(refused.correlation_id, "corr-refused");
    assert_eq!(refused.detail_value("candidate"), Some("ios-simulator:one"));
    assert!(!refused.retryable);

    let garbled = wire.get_health().await.unwrap_err();
    assert_eq!(garbled.code, Code::DaemonUnavailable);
    assert!(garbled.retryable);
    assert_eq!(garbled.causes, [Code::Internal]);
}

#[tokio::test]
async fn requests_reuse_one_connection() {
    let daemon = FakeDaemon::start([healthy(), healthy(), healthy()]).await;
    let wire = daemon.wire();
    for _ in 0..3 {
        wire.get_health().await.unwrap();
    }
    assert!(daemon.received().iter().all(|request| request.connection == 0));
}

#[tokio::test]
async fn a_request_after_the_daemon_closed_an_idle_connection_goes_on_a_new_one() {
    let body = health_body(json!(ProtocolVersion::CURRENT));
    let daemon = FakeDaemon::start([Reply::ThenClose(200, protocol(), body), healthy()]).await;
    let wire = daemon.wire();
    wire.get_health().await.unwrap();
    wire.get_health().await.unwrap();

    let connections: Vec<_> = daemon.received().iter().map(|request| request.connection).collect();
    assert_eq!(connections, [0, 1]);
}

#[tokio::test]
async fn a_silent_daemon_times_out_on_the_injected_clock() {
    let daemon = FakeDaemon::start([Reply::Silent, Reply::Silent]).await;
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let shared: SharedClock = clock.clone();
    let wire = daemon.wire().with_clock(shared);
    // Time passes once the request reached the daemon: before that, it would time out unsent.
    let elapse = |request, nanoseconds| {
        let clock = clock.clone();
        let daemon = &daemon;
        async move {
            daemon.wait_for_requests(request).await;
            clock.wait_for_pending_sleeps(1).await;
            clock.advance_by(nanoseconds);
        }
    };

    let (ordinary, ()) = tokio::join!(wire.get_health(), elapse(1, 60_000_000_000));
    let ordinary = ordinary.unwrap_err();
    assert_eq!(ordinary.code, Code::DaemonUnavailable);
    assert!(ordinary.retryable);

    // An export may still be writing when the transport stops waiting.
    let export: CaptureExportRequest =
        serde_json::from_value(json!({ "exportId": "export-1", "captureId": "capture-1" })).unwrap();
    let budget = u64::try_from(LONG_REQUEST_TIMEOUT.as_nanos()).unwrap();
    let (result, ()) = tokio::join!(wire.export_capture(&export), elapse(2, budget));
    let error = result.unwrap_err();
    assert_eq!(error.code, Code::Timeout);
    assert_eq!(error.detail_value("reason"), Some("capture_export_timeout"));
    assert_eq!(error.detail_value("exportId"), Some("export-1"));
    assert!(daemon.received()[1].body.contains("export-1"));
}

/// The Windows emulator can still be starting when a regular long request expires.
#[cfg(windows)]
#[tokio::test]
async fn cold_start_receives_the_full_guest_boot_budget() {
    let daemon = FakeDaemon::start([Reply::Silent]).await;
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let wire = daemon.wire().with_clock(clock.clone());
    let request =
        trail_api::DeviceStartRequest { device_id: "android-emulator:Pixel_API_36".to_owned(), cold_boot: None };
    let elapse = async {
        daemon.wait_for_requests(1).await;
        clock.wait_for_pending_sleeps(1).await;
        clock.advance_by(600_000_000_000);
        assert_eq!(clock.pending_sleeps(), 1);
        clock.advance_by(60_000_000_000);
        assert_eq!(clock.pending_sleeps(), 0);
    };
    let (result, ()) = tokio::join!(wire.start_device(&request), elapse);
    assert_eq!(result.unwrap_err().code, Code::DaemonUnavailable);
    assert_eq!(daemon.received().len(), 1);
}

/// A wait may last the whole ordinary budget: its request outlives that, so the daemon's own
/// "timed out" answer arrives.
#[tokio::test]
async fn a_wait_outlives_the_ordinary_budget() {
    let daemon = FakeDaemon::start([Reply::Silent, Reply::Silent]).await;
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let shared: SharedClock = clock.clone();
    let wire = daemon.wire().with_clock(shared);
    let ordinary = u64::try_from(REQUEST_TIMEOUT.as_nanos()).unwrap();
    let long = u64::try_from(LONG_REQUEST_TIMEOUT.as_nanos()).unwrap();
    let owner = json!({ "deviceId": "device", "clientKind": "cli", "clientInstanceId": "client" });
    let scroll: ScrollRequest = serde_json::from_value(owner.clone()).unwrap();
    let mut wait = owner;
    wait["policy"] = json!({
        "mode": "settled", "timeoutMilliseconds": 60_000, "pollIntervalMilliseconds": 100, "quietWindowMilliseconds": 300,
    });
    let wait: SynchronizationWaitRequest = serde_json::from_value(wait).unwrap();

    let waits = async {
        assert_eq!(wire.scroll_until(&scroll).await.unwrap_err().code, Code::DaemonUnavailable);
        assert_eq!(clock.now(), long);
        assert_eq!(wire.wait_for_synchronization(&wait).await.unwrap_err().code, Code::DaemonUnavailable);
        assert_eq!(clock.now(), 2 * long);
    };
    let elapse = async {
        for request in 1..=2 {
            daemon.wait_for_requests(request).await;
            clock.wait_for_pending_sleeps(1).await;
            clock.advance_by(ordinary);
            clock.wait_for_pending_sleeps(1).await;
            clock.advance_by(long - ordinary);
        }
    };
    tokio::join!(waits, elapse);
}

/// Hands out the next token each time the daemon is ensured.
struct Rotating {
    daemon: DaemonEndpoint,
    tokens: Mutex<VecDeque<&'static str>>,
}

#[async_trait]
impl TrailClientDaemonLifecycle for Rotating {
    async fn status(&self) -> DaemonStatus {
        DaemonStatus::Stopped
    }

    async fn ensure(&self) -> TrailClientResult<LoadedDaemonState> {
        let token = self.tokens.lock().unwrap().pop_front().expect("one ensure per token");
        let registry = serde_json::from_value(json!({
            "schemaVersion": 1,
            "protocolVersion": ProtocolVersion::CURRENT,
            "pid": 1,
            "processStartIdentity": "darwin:1:100:1",
            "daemonBootId": "boot",
            "baseUrl": self.daemon.base_url,
            "canonicalHost": self.daemon.canonical_host,
            "tokenRelativePath": "credentials/boot.token",
            "createdAt": "2026-08-07T12:00:00Z",
            "readyAt": "2026-08-07T12:00:01Z",
        }))
        .unwrap();
        let endpoint = DaemonEndpoint { bearer_token: token.to_owned(), ..self.daemon.clone() };
        Ok(LoadedDaemonState { registry, endpoint, notice: None })
    }

    async fn existing_endpoint(&self) -> TrailClientResult<Option<LoadedDaemonState>> {
        self.ensure().await.map(Some)
    }
}

fn client(daemon: &FakeDaemon, tokens: [&'static str; 2]) -> TrailClient {
    let lifecycle = Arc::new(Rotating { daemon: daemon.endpoint(), tokens: Mutex::new(tokens.into()) });
    let configuration = TrailClientConfiguration::new(std::env::temp_dir().join("trail-wire-unused"), None);
    TrailClient::with_lifecycle(configuration, trail_api::ClientKind::Cli, "cli-test", lifecycle)
}

#[tokio::test]
async fn a_rejected_credential_is_reloaded_once() {
    let daemon = FakeDaemon::start([refused(401, "unauthenticated"), healthy()]).await;
    let client = client(&daemon, ["old", "new"]);
    client.set_client_name(Some("Codex"));
    client.call(|wire| async move { wire.get_health().await }).await.unwrap();

    let received = daemon.received();
    let credentials: Vec<_> = received.iter().map(|request| request.header("Authorization")).collect();
    assert_eq!(credentials, [Some("Bearer old"), Some("Bearer new")]);
    assert!(received.iter().all(|request| request.header("X-Trail-Client-Name") == Some("Codex")));
}

#[tokio::test]
async fn a_credential_rejected_twice_is_the_answer() {
    let daemon = FakeDaemon::start([refused(401, "unauthenticated"), refused(401, "unauthenticated")]).await;
    let error = client(&daemon, ["old", "new"]).call(|wire| async move { wire.get_health().await }).await.unwrap_err();
    assert_eq!(error.code, Code::Unauthenticated);
    assert_eq!(daemon.received().len(), 2);
}
