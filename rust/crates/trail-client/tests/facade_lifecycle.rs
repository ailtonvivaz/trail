//! What the client's façade asks of the daemon's life cycle, and what each operation sends, against a
//! fake daemon on a loopback port of its own.

use std::collections::VecDeque;
use std::path::Path;
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::{TcpListener, TcpStream};
use trail_api::{ClientKind, ProtocolVersion};
use trail_client::lifecycle::{DaemonReplacing, LoadedDaemonState, SystemDaemonReplacer, TrailClientDaemonLifecycle};
use trail_client::{
    DaemonEndpoint, DaemonStatus, TrailClient, TrailClientConfiguration, TrailClientError,
    TrailClientErrorCode as Code, TrailClientResult,
};
use trail_client_models::{
    ElementInputAction, ElementQuery, ElementWaitCondition, InputAction, InputCompletionPolicy, PhysicalInputAction,
    ScrollDirection, ScrollOptions, ScrollRequest,
};

const DEVICE: &str = "ios-simulator:11111111-2222-3333-4444-555555555555";
const ANDROID_APPLICATION: &str = "com.example_app.release";

#[derive(Debug, Clone)]
struct Received {
    method: String,
    path: String,
    protocol: String,
    shutdown_intent: Option<String>,
    token: String,
    body: Value,
}

type Route = Box<dyn Fn(&str, &str) -> (u16, Value) + Send + Sync>;

struct FakeDaemon {
    host: String,
    received: Arc<Mutex<Vec<Received>>>,
}

impl FakeDaemon {
    /// `route` answers by path and bearer token.
    async fn start(route: impl Fn(&str, &str) -> (u16, Value) + Send + Sync + 'static) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let host = listener.local_addr().unwrap().to_string();
        let received: Arc<Mutex<Vec<Received>>> = Arc::default();
        let route: Arc<Route> = Arc::new(Box::new(route));
        let log = received.clone();
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                tokio::spawn(serve(stream, route.clone(), log.clone()));
            }
        });
        Self { host, received }
    }

    /// Every request fails: for the tests that only look at what was sent.
    async fn refusing() -> Self {
        Self::start(|_, _| (500, failure("internal"))).await
    }

    fn received(&self) -> Vec<Received> {
        self.received.lock().unwrap().clone()
    }

    fn paths(&self) -> Vec<String> {
        self.received().into_iter().map(|request| request.path).collect()
    }

    fn tokens(&self) -> Vec<String> {
        self.received().into_iter().map(|request| request.token).collect()
    }

    fn bodies(&self) -> Vec<Value> {
        self.received().into_iter().map(|request| request.body).collect()
    }

    fn state(&self, token: &str) -> LoadedDaemonState {
        self.state_with(token, "boot-one", 1, ProtocolVersion::CURRENT, ProtocolVersion::CURRENT)
    }

    fn state_with(
        &self,
        token: &str,
        boot: &str,
        pid: i32,
        registry_version: ProtocolVersion,
        endpoint_version: ProtocolVersion,
    ) -> LoadedDaemonState {
        let registry = serde_json::from_value(json!({
            "schemaVersion": 1,
            "protocolVersion": registry_version,
            "pid": pid,
            "processStartIdentity": "darwin:1:100:1",
            "daemonBootId": boot,
            "baseUrl": format!("http://{}", self.host),
            "canonicalHost": self.host,
            "tokenRelativePath": "credentials/boot.token",
            "createdAt": "2026-08-07T12:00:00Z",
            "readyAt": "2026-08-07T12:00:01Z",
        }))
        .unwrap();
        let endpoint = DaemonEndpoint {
            base_url: format!("http://{}", self.host),
            canonical_host: self.host.clone(),
            bearer_token: token.to_owned(),
            daemon_boot_id: boot.to_owned(),
            process_id: pid,
            protocol_version: endpoint_version,
            client_name: None,
        };
        LoadedDaemonState { registry, endpoint, notice: None }
    }
}

async fn serve(mut stream: TcpStream, route: Arc<Route>, log: Arc<Mutex<Vec<Received>>>) {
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
                    let body = serde_json::from_slice(&buffer[end + 4..end + 4 + length]).unwrap_or(Value::Null);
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
        let method = head.split_whitespace().next().unwrap_or_default().to_owned();
        let path = head.split_whitespace().nth(1).unwrap_or_default().to_owned();
        let protocol = head
            .lines()
            .find_map(|line| {
                let (name, value) = line.split_once(':')?;
                name.eq_ignore_ascii_case("X-Trail-Protocol-Version").then(|| value.trim())
            })
            .unwrap_or_default()
            .to_owned();
        let token = head
            .lines()
            .find_map(|line| {
                let (name, value) = line.split_once(':')?;
                name.eq_ignore_ascii_case("authorization").then(|| value.trim().trim_start_matches("Bearer "))
            })
            .unwrap_or_default()
            .to_owned();
        let (status, answer) = route(&path, &token);
        let shutdown_intent = head.lines().find_map(|line| {
            let (name, value) = line.split_once(':')?;
            name.eq_ignore_ascii_case("X-Trail-Shutdown-Intent").then(|| value.trim().to_owned())
        });
        log.lock().unwrap().push(Received { method, path, protocol: protocol.clone(), token, body, shutdown_intent });
        let answer = answer.to_string();
        // As the daemon does: it answers in the version it was asked in.
        let response = format!(
            "HTTP/1.1 {status} Status\r\nContent-Length: {}\r\nX-Trail-Protocol-Version: {}\r\n\r\n{answer}",
            answer.len(),
            protocol
        );
        if stream.write_all(response.as_bytes()).await.is_err() {
            return;
        }
    }
}

/// Hands out the states a test queued and counts what it was asked.
#[derive(Default)]
struct Lifecycle {
    status: Mutex<Option<DaemonStatus>>,
    ensure_states: Mutex<VecDeque<LoadedDaemonState>>,
    existing_states: Mutex<VecDeque<Option<LoadedDaemonState>>>,
    calls: Mutex<Vec<&'static str>>,
}

impl Lifecycle {
    fn ensuring(states: impl IntoIterator<Item = LoadedDaemonState>) -> Arc<Self> {
        Arc::new(Self { ensure_states: Mutex::new(states.into_iter().collect()), ..Self::default() })
    }

    fn existing(states: impl IntoIterator<Item = Option<LoadedDaemonState>>) -> Arc<Self> {
        Arc::new(Self { existing_states: Mutex::new(states.into_iter().collect()), ..Self::default() })
    }

    fn count(&self, call: &str) -> usize {
        self.calls.lock().unwrap().iter().filter(|made| **made == call).count()
    }
}

#[async_trait]
impl TrailClientDaemonLifecycle for Lifecycle {
    async fn status(&self) -> DaemonStatus {
        self.calls.lock().unwrap().push("status");
        self.status.lock().unwrap().clone().unwrap_or(DaemonStatus::Stopped)
    }

    async fn ensure(&self) -> TrailClientResult<LoadedDaemonState> {
        self.calls.lock().unwrap().push("ensure");
        self.ensure_states
            .lock()
            .unwrap()
            .pop_front()
            .ok_or_else(|| TrailClientError::new(Code::Internal, "Unexpected ensure call in test."))
    }

    async fn existing_endpoint(&self) -> TrailClientResult<Option<LoadedDaemonState>> {
        self.calls.lock().unwrap().push("existing");
        Ok(self.existing_states.lock().unwrap().pop_front().flatten())
    }
}

fn client_of(lifecycle: &Arc<Lifecycle>, kind: ClientKind, instance: &str) -> TrailClient {
    let configuration = TrailClientConfiguration::new(std::env::temp_dir().join("trail-facade-unused"), None);
    TrailClient::with_lifecycle(configuration, kind, instance, lifecycle.clone())
}

fn client(lifecycle: &Arc<Lifecycle>) -> TrailClient {
    client_of(lifecycle, ClientKind::Test, "test-client-01")
}

fn metadata() -> Value {
    json!({ "protocolVersion": ProtocolVersion::CURRENT, "correlationId": "corr-facade" })
}

fn failure(code: &str) -> Value {
    json!({
        "ok": false,
        "error": {
            "code": code,
            "message": "The request was refused.",
            "retryable": false,
            "correlationId": "corr-refused",
            "details": [],
            "causes": [],
        },
    })
}

fn health(boot: &str) -> Value {
    json!({ "status": "ready", "daemonBootId": boot, "adapters": [], "metadata": metadata() })
}

fn assert_identity(body: &Value, kind: &str, instance: &str) {
    assert_eq!(body["deviceId"], DEVICE);
    assert_eq!(body["clientKind"], kind);
    assert_eq!(body["clientInstanceId"], instance);
}

#[tokio::test]
async fn a_scenario_start_requires_compatible_registry_and_endpoint_versions_even_after_validation() {
    let daemon =
        FakeDaemon::start(|_, _| (200, json!({ "valid": true, "diagnostics": [], "metadata": metadata() }))).await;
    for (registry_minor, endpoint_minor) in [(1, 1), (2, 2), (2, 3), (3, 2)] {
        for validated in [false, true] {
            let old = daemon.state_with(
                "old",
                "boot-one",
                1,
                ProtocolVersion { major: 0, minor: registry_minor },
                ProtocolVersion { major: 0, minor: endpoint_minor },
            );
            let states = if validated { vec![daemon.state("current"), old] } else { vec![old] };
            let client = client(&Lifecycle::ensuring(states));
            if validated {
                client.validate_scenario("source", "example").await.unwrap();
            }
            let sent = daemon.received().len();
            let options = Default::default();
            let start = client.start_scenario_run(DEVICE, "source", "example", &options, Default::default());
            let error = trail_client::TrailCallConfirmation::confirmed(true, start).await.unwrap_err();
            assert_eq!(error.code, Code::ProtocolMismatch);
            assert_eq!(daemon.received().len(), sent);
        }
    }
}

#[tokio::test]
async fn a_scenario_start_is_never_resent_after_an_authentication_failure() {
    let daemon = FakeDaemon::start(|_, _| (401, failure("unauthenticated"))).await;
    let client = client(&Lifecycle::ensuring([daemon.state("first"), daemon.state("second")]));
    let error = client
        .start_scenario_run(DEVICE, "source", "example", &Default::default(), Default::default())
        .await
        .unwrap_err();
    assert_eq!(error.code, Code::Unauthenticated);
    assert_eq!(daemon.tokens(), ["first"]);
}

#[tokio::test]
async fn daemon_status_is_read_only() {
    let daemon = FakeDaemon::refusing().await;
    let lifecycle = Lifecycle::ensuring([]);
    assert_eq!(client(&lifecycle).daemon_status().await, DaemonStatus::Stopped);
    assert_eq!(*lifecycle.calls.lock().unwrap(), ["status"]);
    assert!(daemon.received().is_empty());
}

#[tokio::test]
async fn daemon_health_is_existing_only_and_answers_none_when_the_daemon_is_absent() {
    let daemon = FakeDaemon::refusing().await;
    let lifecycle = Lifecycle::existing([None]);
    assert_eq!(client(&lifecycle).daemon_health().await.unwrap(), None);
    assert_eq!(*lifecycle.calls.lock().unwrap(), ["existing"]);
    assert!(daemon.received().is_empty());
}

#[tokio::test]
async fn daemon_health_validates_the_registered_boot_identity() {
    let daemon = FakeDaemon::start(|_, _| (200, health("boot-one"))).await;
    let lifecycle = Lifecycle::existing([Some(daemon.state("health-token"))]);
    let health = client(&lifecycle).daemon_health().await.unwrap().unwrap();
    assert_eq!(health.daemon_boot_id, "boot-one");
    assert_eq!(lifecycle.count("ensure"), 0);
    assert_eq!(daemon.tokens(), ["health-token"]);
}

#[tokio::test]
async fn daemon_health_rejects_a_stale_daemon_response() {
    let daemon = FakeDaemon::start(|_, _| (200, health("different-boot"))).await;
    let lifecycle = Lifecycle::existing([Some(daemon.state("health-token"))]);
    let error = client(&lifecycle).daemon_health().await.unwrap_err();
    assert_eq!(error.code, Code::DaemonUnavailable);
    assert_eq!(error.detail_value("reason"), Some("daemon_boot_identity_mismatch"));
    assert_eq!(lifecycle.count("ensure"), 0);
}

#[tokio::test]
async fn daemon_health_refreshes_credentials_without_spawning() {
    let daemon = FakeDaemon::start(|_, token| match token {
        "expired-token" => (401, failure("unauthenticated")),
        _ => (200, health("boot-one")),
    })
    .await;
    let lifecycle = Lifecycle::existing([Some(daemon.state("expired-token")), Some(daemon.state("fresh-token"))]);
    assert!(client(&lifecycle).daemon_health().await.unwrap().is_some());
    assert_eq!((lifecycle.count("ensure"), lifecycle.count("existing")), (0, 2));
    assert_eq!(daemon.tokens(), ["expired-token", "fresh-token"]);
}

#[tokio::test]
async fn host_readiness_uses_the_ensured_daemon_and_returns_typed_probes() {
    let daemon = FakeDaemon::start(|_, _| {
        let probe = json!({
            "adapterId": "ios-simulator",
            "platform": "ios",
            "status": "ready",
            "availableDeviceCount": 1,
        });
        (200, json!({ "canUseTrail": true, "probes": [probe], "metadata": metadata() }))
    })
    .await;
    let lifecycle = Lifecycle::ensuring([daemon.state("doctor-token")]);
    let report = client(&lifecycle).host_readiness().await.unwrap();
    assert!(report.can_use_trail);
    let probes = serde_json::to_value(&report.probes).unwrap();
    assert_eq!(probes.as_array().unwrap().len(), 1);
    assert_eq!(probes[0]["status"], "ready");
    assert_eq!(probes[0]["platform"], "ios");
    assert_eq!(lifecycle.count("ensure"), 1);
    assert_eq!(daemon.tokens(), ["doctor-token"]);
}

#[tokio::test]
async fn ensure_daemon_exposes_the_verified_registered_daemon() {
    let daemon = FakeDaemon::refusing().await;
    let current = ProtocolVersion::CURRENT;
    let lifecycle = Lifecycle::ensuring([daemon.state_with("token-one", "boot-one", 41, current, current)]);
    let running = client(&lifecycle).ensure_daemon().await.unwrap();
    assert_eq!(running.daemon_boot_id, "boot-one");
    assert_eq!(running.process_id, 41);
    assert_eq!(running.base_url, format!("http://{}", daemon.host));
    assert_eq!(running.protocol_version, current);
}

#[tokio::test]
async fn shutdown_does_not_start_an_absent_daemon() {
    let daemon = FakeDaemon::refusing().await;
    let lifecycle = Lifecycle::existing([None]);
    assert_eq!(client(&lifecycle).shutdown_daemon().await.unwrap(), None);
    assert_eq!(*lifecycle.calls.lock().unwrap(), ["existing"]);
    assert!(daemon.received().is_empty());
}

#[tokio::test]
async fn a_shutdown_refreshes_through_the_existing_endpoint_without_ensuring() {
    let daemon = FakeDaemon::start(|_, token| match token {
        "expired-token" => (401, failure("unauthenticated")),
        _ => (202, json!({ "accepted": true, "daemonBootId": "boot-one", "metadata": metadata() })),
    })
    .await;
    let lifecycle = Lifecycle::existing([Some(daemon.state("expired-token")), Some(daemon.state("fresh-token"))]);
    let result = client(&lifecycle).shutdown_daemon().await.unwrap();
    assert!(result.is_some_and(|result| result.accepted));
    assert_eq!((lifecycle.count("ensure"), lifecycle.count("existing")), (0, 2));
    assert_eq!(daemon.tokens(), ["expired-token", "fresh-token"]);
}

#[tokio::test]
async fn conditional_retirement_and_explicit_stop_use_distinct_authenticated_routes_on_the_registered_protocol() {
    let current = ProtocolVersion::CURRENT;
    let previous = ProtocolVersion { minor: current.minor - 1, ..current };
    let daemon = FakeDaemon::start(move |path, _| {
        if path == "/v0/daemon/retire" {
            return (404, failure("capability_unavailable"));
        }
        (
            202,
            json!({
                "accepted": true, "daemonBootId": "boot-one",
                "metadata": { "protocolVersion": previous, "correlationId": "corr-stop" }
            }),
        )
    })
    .await;
    let unsupported = daemon.state("registered-token");
    let error = SystemDaemonReplacer.request_retirement(&unsupported.endpoint, 2_000_000_000).await.unwrap_err();
    assert_eq!(error.code, Code::CapabilityUnavailable);
    assert_eq!(daemon.paths(), ["/v0/daemon/retire"]);

    let state = daemon.state_with("registered-token", "boot-one", 1, previous, previous);

    let lifecycle = Lifecycle::existing([Some(state)]);
    let result = client(&lifecycle).shutdown_daemon().await.unwrap().unwrap();
    assert!(result.accepted);
    assert_eq!(lifecycle.count("ensure"), 0);
    assert_eq!(daemon.paths(), ["/v0/daemon/retire", "/v0/daemon/shutdown"]);
    assert_eq!(daemon.received()[0].shutdown_intent, None);
    assert_eq!(daemon.received()[1].shutdown_intent.as_deref(), Some("stop"));
    for (request, version) in daemon.received().into_iter().zip([current, previous]) {
        assert_eq!(request.method, "POST");
        assert_eq!(request.protocol, version.to_string());
        assert_eq!(request.token, "registered-token");
    }
}

/// The protocol of the last daemons without `/v0/daemon/retire`.
const BEFORE_RETIREMENT: ProtocolVersion = ProtocolVersion { major: 0, minor: 6 };

fn session_of(owners: &[(&str, &str, &str)], claims: Value) -> Value {
    let owners: Vec<Value> = owners
        .iter()
        .map(|(kind, instance, operation)| {
            json!({
                "ownerId": "owner-1", "clientKind": kind, "clientInstanceId": instance, "operation": operation,
                "correlationId": "corr-owner", "acquiredMonotonicNanoseconds": 1
            })
        })
        .collect();
    json!({
        "deviceId": DEVICE, "sessionId": "session-1", "daemonBootId": "boot-one", "generation": 1,
        "state": "ready", "readiness": "ready", "owners": owners, "claims": claims, "refcount": owners.len(),
        "health": "healthy", "createdMonotonicNanoseconds": 1, "staleReleaseCount": 0
    })
}

fn setup_with(job: Option<Value>) -> Value {
    let mut entry = json!({ "platform": "ios", "status": "ready", "plan": [] });
    if let Some(job) = job {
        entry["job"] = job;
    }
    json!([entry])
}

fn setup_job(outcome: Option<&str>) -> Value {
    let mut job = json!({
        "id": "job-1", "platform": "ios", "steps": ["download"], "phase": "downloading", "consecutiveFailures": 0,
        "startedAtMilliseconds": 1, "updatedAtMilliseconds": 2
    });
    if let Some(outcome) = outcome {
        job["outcome"] = outcome.into();
    }
    job
}

/// Asks a daemon that predates retirement to go; answers the result and the paths it was asked.
async fn retire_published(
    sessions: Option<Value>,
    platforms: Value,
    boot: &'static str,
) -> (TrailClientResult<()>, Vec<String>) {
    let daemon = FakeDaemon::start(move |path, _| {
        let metadata = json!({ "protocolVersion": BEFORE_RETIREMENT, "correlationId": "corr-published" });
        match (path, &sessions) {
            ("/v0/sessions", Some(sessions)) => (200, json!({ "sessions": sessions, "metadata": metadata })),
            ("/v0/platform-setup", _) => (
                200,
                json!({
                    "platforms": platforms, "disk": { "freeBytes": 1, "volume": "Data" }, "metadata": metadata
                }),
            ),
            ("/v0/daemon/shutdown", _) => {
                (202, json!({ "accepted": true, "daemonBootId": boot, "metadata": metadata }))
            }
            _ => (500, failure("internal")),
        }
    })
    .await;
    let state = daemon.state_with("registered-token", "boot-one", 1, BEFORE_RETIREMENT, BEFORE_RETIREMENT);
    let result = SystemDaemonReplacer.request_retirement(&state.endpoint, 2_000_000_000).await;
    assert!(daemon.received().iter().all(|request| request.protocol == BEFORE_RETIREMENT.to_string()));
    (result, daemon.paths())
}

#[tokio::test]
async fn an_idle_daemon_that_predates_retirement_is_stopped() {
    let passive = [
        ("daemon", "traild-observations", "applications.observe-changes"),
        ("daemon", "traild-crash-capture", "crash-capture.applications"),
    ];
    for sessions in [json!([]), json!([session_of(&[], json!([]))]), json!([session_of(&passive, json!([]))])] {
        for platforms in [setup_with(None), setup_with(Some(setup_job(Some("succeeded"))))] {
            let (result, paths) = retire_published(Some(sessions.clone()), platforms, "boot-one").await;
            result.unwrap();
            assert_eq!(paths, ["/v0/sessions", "/v0/platform-setup", "/v0/daemon/shutdown"]);
        }
    }
}

#[tokio::test]
async fn a_daemon_that_predates_retirement_keeps_running_while_anything_uses_it() {
    let claim = json!([{ "claimId": "claim-1", "kind": "scenarioRun", "ownerId": "owner-1" }]);
    let busy = [
        (json!([session_of(&[("cli", "cli-1", "capture.video")], json!([]))]), setup_with(None)),
        (json!([session_of(&[("daemon", "daemon-boot-one", "device.use")], json!([]))]), setup_with(None)),
        (json!([session_of(&[], json!([])), session_of(&[], claim)]), setup_with(None)),
        (json!([]), setup_with(Some(setup_job(None)))),
    ];
    for (sessions, platforms) in busy {
        let (result, paths) = retire_published(Some(sessions), platforms, "boot-one").await;
        let error = result.unwrap_err();
        assert_eq!((error.code, error.detail_value("reason")), (Code::DaemonUnavailable, Some("daemon_busy")));
        assert_eq!(paths, ["/v0/sessions", "/v0/platform-setup"]);
    }
}

#[tokio::test]
async fn a_daemon_that_predates_retirement_is_left_alone_when_its_activity_is_unknown() {
    let (result, paths) = retire_published(None, setup_with(None), "boot-one").await;
    assert_eq!(result.unwrap_err().code, Code::Internal);
    assert_eq!(paths, ["/v0/sessions"]);

    let (result, _) = retire_published(Some(json!([])), setup_with(None), "different-boot").await;
    assert_eq!(result.unwrap_err().code, Code::ProtocolMismatch);
}

#[tokio::test]
async fn retirement_requires_confirmation_from_the_registered_boot_and_preserves_a_busy_refusal() {
    for (accepted, boot) in [(false, "boot-one"), (true, "different-boot"), (true, "boot-one")] {
        let daemon = FakeDaemon::start(move |_, _| {
            (202, json!({ "accepted": accepted, "daemonBootId": boot, "metadata": metadata() }))
        })
        .await;
        let state = daemon.state("registered-token");
        let reply = SystemDaemonReplacer.request_retirement(&state.endpoint, 2_000_000_000).await;
        if accepted && boot == "boot-one" {
            reply.unwrap();
        } else {
            assert_eq!(reply.unwrap_err().code, Code::ProtocolMismatch);
        }
        assert_eq!(daemon.paths(), ["/v0/daemon/retire"]);
    }

    let daemon = FakeDaemon::start(|_, _| {
        let mut envelope = failure("daemon_unavailable");
        envelope["error"]["details"] = json!([{ "key": "reason", "value": "daemon_busy" }]);
        (503, envelope)
    })
    .await;
    let state = daemon.state("registered-token");
    let error = SystemDaemonReplacer.request_retirement(&state.endpoint, 2_000_000_000).await.unwrap_err();
    assert_eq!(error.code, Code::DaemonUnavailable);
    assert_eq!(error.detail_value("reason"), Some("daemon_busy"));
    assert_eq!(daemon.paths(), ["/v0/daemon/retire"]);
}

#[tokio::test]
async fn an_operation_reloads_credentials_and_retries_once_after_a_401() {
    let daemon = FakeDaemon::start(|_, token| match token {
        "expired-token" => (401, failure("unauthenticated")),
        _ => (200, json!({ "devices": [], "diagnostics": [], "metadata": metadata() })),
    })
    .await;
    let lifecycle = Lifecycle::ensuring([daemon.state("expired-token"), daemon.state("fresh-token")]);
    assert!(client(&lifecycle).devices().await.unwrap().devices.is_empty());
    assert_eq!(daemon.tokens(), ["expired-token", "fresh-token"]);
    assert_eq!(lifecycle.count("ensure"), 2);
}

#[tokio::test]
async fn a_second_401_is_terminal_and_never_loops() {
    let daemon = FakeDaemon::start(|_, _| (401, failure("unauthenticated"))).await;
    let lifecycle = Lifecycle::ensuring([daemon.state("expired-one"), daemon.state("expired-two")]);
    let error = client(&lifecycle).devices().await.unwrap_err();
    assert_eq!(error.code, Code::Unauthenticated);
    assert_eq!(daemon.tokens(), ["expired-one", "expired-two"]);
    assert_eq!(lifecycle.count("ensure"), 2);
}

#[tokio::test]
async fn a_session_probe_sends_the_stable_client_identity_in_its_body() {
    let daemon = FakeDaemon::refusing().await;
    let client = client(&Lifecycle::ensuring([daemon.state("token")]));
    client.probe_session(DEVICE).await.unwrap_err();
    assert_identity(&daemon.bodies()[0], "test", "test-client-01");
}

#[tokio::test]
async fn tool_discovery_sends_the_stable_client_identity_through_the_facade() {
    let daemon = FakeDaemon::start(|_, _| {
        let report = json!({
            "providerId": "test-tools",
            "deviceId": DEVICE,
            "sessionId": "session-1",
            "generation": 1,
            "capabilities": [],
            "metadata": metadata(),
        });
        (200, report)
    })
    .await;
    let lifecycle = Lifecycle::ensuring([daemon.state("token")]);
    let report = client_of(&lifecycle, ClientKind::Test, "test-tools-01").tool_capabilities(DEVICE).await.unwrap();
    assert_identity(&daemon.bodies()[0], "test", "test-tools-01");
    assert_eq!(report.provider_id, "test-tools");
}

#[tokio::test]
async fn a_log_backfill_applies_the_public_defaults_and_forwards_its_complete_identity() {
    let daemon = FakeDaemon::start(|_, _| {
        let result = json!({
            "deviceId": DEVICE,
            "sessionId": "session-1",
            "generation": 1,
            "scope": "application",
            "applicationId": ANDROID_APPLICATION,
            "limit": 200,
            "lookbackSeconds": 30,
            "entries": [],
            "truncated": false,
            "droppedLineCount": 0,
            "diagnostics": [],
            "metadata": metadata(),
        });
        (200, result)
    })
    .await;
    let lifecycle = Lifecycle::ensuring([daemon.state("token")]);
    let client = client_of(&lifecycle, ClientKind::Cli, "cli-logs-01");
    let scope = trail_api::LogBackfillScope::Application;
    let result = client.read_log_backfill(DEVICE, scope, Some(ANDROID_APPLICATION), 200, 30, None).await.unwrap();
    let body = &daemon.bodies()[0];
    assert_identity(body, "cli", "cli-logs-01");
    assert_eq!(body["scope"], "application");
    assert_eq!(body["applicationId"], ANDROID_APPLICATION);
    assert_eq!(body["limit"], 200);
    assert_eq!(body["lookbackSeconds"], 30);
    assert_eq!((result.limit, result.lookback_seconds), (200, 30));
}

/// The three operations that observe one application, run with an application ID.
async fn observe_application(client: &TrailClient, operation: usize, application: &str) -> Option<TrailClientError> {
    match operation {
        0 => client
            .read_log_backfill(DEVICE, trail_api::LogBackfillScope::Application, Some(application), 200, 30, None)
            .await
            .err(),
        1 => client
            .follow_logs(DEVICE, trail_client_models::LogBackfillScope::Application, Some(application), None)
            .await
            .err(),
        _ => client.sample_performance(DEVICE, Some(application), None).await.err(),
    }
}

#[tokio::test]
async fn logs_follow_and_performance_accept_canonical_android_application_ids() {
    for application in [ANDROID_APPLICATION, "com.example_.release_"] {
        for operation in 0..3 {
            let lifecycle = Lifecycle::ensuring([]);
            let error = observe_application(&client(&lifecycle), operation, application).await.unwrap();
            // The call got as far as the daemon.
            assert_eq!(error.code, Code::Internal, "{application} {operation}");
            assert_eq!(error.message, "Unexpected ensure call in test.");
            assert_eq!(lifecycle.count("ensure"), 1);
        }
    }
}

#[tokio::test]
async fn unsafe_application_ids_fail_before_daemon_startup_for_logs_follow_and_performance() {
    let oversized = "a".repeat(256);
    let unsafe_ids = [
        "com.example;id",
        "com.example$(id)",
        "com.example app",
        "com..example",
        "com._example",
        "com.example-",
        oversized.as_str(),
    ];
    for application in unsafe_ids {
        for operation in 0..3 {
            let lifecycle = Lifecycle::ensuring([]);
            let error = observe_application(&client(&lifecycle), operation, application).await.unwrap();
            assert_eq!(error.code, Code::InvalidArgument, "{application} {operation}");
            assert_eq!(error.detail_value("field"), Some("applicationId"), "{application} {operation}");
            assert_eq!(lifecycle.count("ensure"), 0);
        }
    }
}

#[tokio::test]
async fn every_invalid_log_backfill_request_fails_before_daemon_startup() {
    use trail_api::LogBackfillScope::{Application, Device};
    let oversized = "a".repeat(256);
    let requests = [
        ("", Device, None, 1, 1),
        (DEVICE, Device, Some("com.example.app"), 1, 1),
        (DEVICE, Application, None, 1, 1),
        (DEVICE, Application, Some("com..example"), 1, 1),
        (DEVICE, Application, Some(oversized.as_str()), 1, 1),
        (DEVICE, Device, None, 0, 1),
        (DEVICE, Device, None, 2001, 1),
        (DEVICE, Device, None, 1, 0),
        (DEVICE, Device, None, 1, 301),
    ];
    for (device, scope, application, limit, lookback) in requests {
        let lifecycle = Lifecycle::ensuring([]);
        let result = client(&lifecycle).read_log_backfill(device, scope, application, limit, lookback, None).await;
        let label = format!("{device} {application:?} {limit} {lookback}");
        assert_eq!(result.unwrap_err().code, Code::InvalidArgument, "{label}");
        assert_eq!(lifecycle.count("ensure"), 0, "{label}");
    }
}

#[tokio::test]
async fn output_operations_send_the_stable_client_and_application_identities() {
    let daemon = FakeDaemon::refusing().await;
    let lifecycle = Lifecycle::ensuring([daemon.state("token"), daemon.state("token"), daemon.state("token")]);
    let client = client(&lifecycle);
    client.screen_info(DEVICE).await.unwrap_err();
    client.capture_screen_image(DEVICE).await.unwrap_err();
    client.capture_perception_snapshot(DEVICE, Some("com.example.app")).await.unwrap_err();

    assert_eq!(daemon.paths(), ["/v0/screen-info", "/v0/screen-images", "/v0/perception-snapshots"]);
    let bodies = daemon.bodies();
    for body in &bodies {
        assert_identity(body, "test", "test-client-01");
    }
    assert_eq!(bodies[2]["applicationId"], "com.example.app");
}

#[tokio::test]
async fn an_input_generates_one_canonical_action_id_and_forwards_the_client_identity() {
    let daemon = FakeDaemon::refusing().await;
    let lifecycle = Lifecycle::ensuring([daemon.state("token")]);
    let client = client_of(&lifecycle, ClientKind::Cli, "cli-r3");
    let action = InputAction::Physical(PhysicalInputAction::Home);
    client.perform_input(DEVICE, action, InputCompletionPolicy::dispatch(), false, None).await.unwrap_err();
    let body = &daemon.bodies()[0];
    assert_identity(body, "cli", "cli-r3");
    let action_id = body["actionId"].as_str().unwrap();
    assert_eq!(uuid::Uuid::parse_str(action_id).unwrap().to_string(), action_id);
    assert_eq!(body["action"]["kind"], "home");
    assert_eq!(body["action"]["scope"], "physical");
}

/// Answers each input with a receipt that names the action ID the request carried.
async fn echoing_input_daemon() -> (FakeDaemon, Arc<Mutex<Vec<Value>>>) {
    let requests: Arc<Mutex<Vec<Value>>> = Arc::default();
    let seen = requests.clone();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let host = listener.local_addr().unwrap().to_string();
    tokio::spawn(async move {
        let Ok((mut stream, _)) = listener.accept().await else { return };
        let mut buffer = Vec::new();
        let body: Value = loop {
            if let Some(end) = buffer.windows(4).position(|window| window == b"\r\n\r\n")
                && let Ok(body) = serde_json::from_slice(&buffer[end + 4..])
            {
                break body;
            }
            let mut chunk = [0; 4096];
            match stream.read(&mut chunk).await {
                Ok(0) | Err(_) => return,
                Ok(count) => buffer.extend_from_slice(&chunk[..count]),
            }
        };
        let summary = json!({ "kind": "tap", "scope": "physical" });
        let receipt = json!({
            "actionId": body["actionId"],
            "deviceId": DEVICE,
            "sessionId": "session-1",
            "generation": 1,
            "sequence": 1,
            "kind": "tap",
            "scope": "physical",
            "outcome": "performed",
            "action": summary,
            "timing": {
                "queueNanoseconds": 1,
                "resolutionNanoseconds": 1,
                "dispatchNanoseconds": 1,
                "totalNanoseconds": 3,
            },
        });
        seen.lock().unwrap().push(body);
        let answer = json!({ "receipt": receipt, "metadata": metadata() }).to_string();
        let response = format!(
            "HTTP/1.1 200 Status\r\nContent-Length: {}\r\nX-Trail-Protocol-Version: {}\r\n\r\n{answer}",
            answer.len(),
            ProtocolVersion::CURRENT
        );
        if stream.write_all(response.as_bytes()).await.is_ok() {
            // Held open until the client hangs up.
            let mut rest = [0; 64];
            while matches!(stream.read(&mut rest).await, Ok(count) if count > 0) {}
        }
    });
    (FakeDaemon { host, received: Arc::default() }, requests)
}

#[tokio::test]
async fn an_input_receipt_carries_the_action_id_of_its_request() {
    let (daemon, requests) = echoing_input_daemon().await;
    let lifecycle = Lifecycle::ensuring([daemon.state("token")]);
    let client = client_of(&lifecycle, ClientKind::Cli, "cli-r3");
    let action = InputAction::Physical(PhysicalInputAction::Home);
    let receipt = client.perform_input(DEVICE, action, InputCompletionPolicy::dispatch(), false, None).await.unwrap();
    assert_eq!(requests.lock().unwrap()[0]["actionId"], receipt.action_id.as_str());
}

fn element_tap() -> InputAction {
    let query: ElementQuery = serde_json::from_value(json!({ "value": "Pagar" })).unwrap();
    InputAction::Element(ElementInputAction::Tap {
        application: trail_client_models::ApplicationTarget::Identifier("app.example".to_owned()),
        query,
    })
}

#[tokio::test]
async fn a_scroll_forwards_the_request_and_the_agent_variant_asks_for_the_agent_projection() {
    let daemon = FakeDaemon::start(|_, _| {
        let result = json!({
            "deviceId": DEVICE,
            "applicationId": "app.example",
            "scroll": { "swipes": 2, "direction": "down", "reachedEnd": false },
            "metadata": metadata(),
        });
        (200, result)
    })
    .await;
    let lifecycle = Lifecycle::ensuring([daemon.state("token"), daemon.state("token")]);
    let client = client_of(&lifecycle, ClientKind::Mcp, "mcp-scroll");
    let until: ElementWaitCondition =
        serde_json::from_value(json!({ "query": { "value": "Pagar" }, "until": "actionable" })).unwrap();
    let request = ScrollRequest::new(ScrollOptions {
        application_id: Some("app.example".to_owned()),
        until: Some(until),
        direction: ScrollDirection::Down,
        max_swipes: 5,
        timeout_milliseconds: 4_000,
        ..ScrollOptions::default()
    })
    .unwrap();

    let result = client.scroll(DEVICE, request.clone()).await.unwrap();
    client.scroll_agent(DEVICE, request).await.unwrap();

    let bodies = daemon.bodies();
    assert_eq!(bodies.len(), 2);
    assert_eq!(bodies[0].get("perceptionProjection"), None);
    assert_eq!(bodies[1]["perceptionProjection"], "agent");
    assert_identity(&bodies[0], "mcp", "mcp-scroll");
    assert_eq!(bodies[0]["applicationId"], "app.example");
    assert_eq!(bodies[0]["until"]["query"]["value"], "Pagar");
    assert_eq!(bodies[0]["until"]["until"], "actionable");
    assert_eq!(bodies[0]["direction"], "down");
    assert_eq!(bodies[0]["maxSwipes"], 5);
    assert_eq!(bodies[0]["timeoutMs"], 4_000);
    assert_eq!(result.scroll.swipes, 2);
    assert_eq!(result.application_id, "app.example");
}

#[test]
fn a_scroll_never_waits_for_an_element_to_disappear_and_keeps_max_swipes_in_range() {
    let disappears: ElementWaitCondition =
        serde_json::from_value(json!({ "query": { "value": "Loading" }, "until": "disappears" })).unwrap();
    let refused = [
        ScrollOptions { until: Some(disappears), ..ScrollOptions::default() },
        ScrollOptions { max_swipes: 0, ..ScrollOptions::default() },
        ScrollOptions { max_swipes: trail_client_models::ScrollLimits::MAXIMUM_SWIPES + 1, ..ScrollOptions::default() },
        ScrollOptions { timeout_milliseconds: 0, ..ScrollOptions::default() },
    ];
    for options in refused {
        assert!(ScrollRequest::new(options.clone()).is_err(), "{options:?}");
    }
}

#[tokio::test]
async fn scroll_into_view_reaches_the_wire_for_an_element_action_and_is_refused_for_a_physical_one() {
    let daemon = FakeDaemon::refusing().await;
    let client = client(&Lifecycle::ensuring([daemon.state("token")]));
    let dispatch = InputCompletionPolicy::dispatch;
    client.perform_input(DEVICE, element_tap(), dispatch(), true, None).await.unwrap_err();
    assert_eq!(daemon.bodies()[0]["scrollIntoView"], true);
    let home = InputAction::Physical(PhysicalInputAction::Home);
    let error = client.perform_input(DEVICE, home, dispatch(), true, None).await.unwrap_err();
    assert_eq!(error.code, Code::InvalidArgument);
    assert_eq!(daemon.received().len(), 1);
}

#[tokio::test]
async fn an_empty_device_id_fails_before_daemon_startup() {
    let lifecycle = Lifecycle::ensuring([]);
    let error = client(&lifecycle).probe_session("").await.unwrap_err();
    assert_eq!(error.code, Code::InvalidArgument);
    assert_eq!(lifecycle.count("ensure"), 0);
}

#[test]
fn trail_home_remains_the_highest_priority_data_directory() {
    let environment = |name: &str| match name {
        "TRAIL_HOME" => Some("/tmp/trail-test".to_owned()),
        "LOCALAPPDATA" => Some("/ignored/local-app-data".to_owned()),
        "XDG_DATA_HOME" => Some("/ignored/xdg".to_owned()),
        _ => None,
    };
    let configuration = TrailClientConfiguration::development_default(&environment, Path::new("/ignored/home"));
    assert_eq!(configuration.data_directory, std::path::absolute("/tmp/trail-test").unwrap());
}
