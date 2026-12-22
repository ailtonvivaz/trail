//! `/v0/log-follows` apart from its socket: the open, the entries and drops in order, how the
//! follow ends, and how a client that leaves or falls behind is let go, on a fake device's Session.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use serde_json::{Value, json};
use tokio::sync::Notify;
use trail_api::ProtocolVersion;
use trail_base::{
    Buffering, Capabilities, CapabilityRequest, DeviceId, DeviceNamespace, EventSender, TrailError, TrailErrorCode,
    TrailResult, event_stream,
};
use trail_daemon::wire::{
    DaemonLogFollowOutbound, DaemonLogFollowWireResponse, DaemonLogFollowWireSession, DaemonLogFollowWireSessionOptions,
};
use trail_daemon_application::{DaemonApplication, DaemonApplicationConfiguration};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_diagnostics::{
    LogBackfillProviderPayload, LogBackfillRequest, LogEntry, LogFollowDrop, LogFollowDropReason,
    LogFollowProviderEvent, LogFollowProviderSubscription, LogFollowRequest, LogSeverity, LogsToolProvider,
    Subscription,
};
use trail_logging::{Area, Logger};
use trail_session::testing::{FakeIdGenerator, FakeRuntimeClock, FakeSessionAdapter, FakeSessionStage};
use trail_tools::{
    ToolCapabilityAvailability, ToolCapabilityId, ToolCapabilityStatus, ToolOperationAvailability, ToolProvider,
    ToolSessionContext,
};

const WAIT: Duration = Duration::from_secs(10);

type Feed = EventSender<TrailResult<LogFollowProviderEvent>>;

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// The device's log, fed by the test: each follow gets a feed of its own.
#[derive(Default)]
struct LogTools {
    feed: Mutex<Option<Feed>>,
    closes: Arc<AtomicUsize>,
    closed: Arc<Notify>,
}

impl LogTools {
    fn feed(&self) -> Feed {
        lock(&self.feed).clone().expect("no follow was opened")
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
    adapter: Arc<FakeSessionAdapter>,
    tools: Arc<LogTools>,
    application: Arc<DaemonApplication>,
    _home: tempfile::TempDir,
}

impl Fixture {
    fn wire(&self, connection_id: &str) -> DaemonLogFollowWireSession {
        self.wire_limited(connection_id, 16_384)
    }

    fn wire_limited(&self, connection_id: &str, maximum_message_bytes: usize) -> DaemonLogFollowWireSession {
        DaemonLogFollowWireSession::new(DaemonLogFollowWireSessionOptions {
            application: self.application.clone(),
            connection_id: connection_id.to_owned(),
            selected_version: ProtocolVersion::CURRENT,
            client_name: None,
            maximum_message_bytes,
            logger: Logger::new(Area::Daemon, "tests"),
        })
        .unwrap()
    }

    fn only_session(&self) -> trail_runtime::SessionSnapshot {
        self.application.session_snapshots().unwrap().into_iter().next().expect("no Session")
    }

    async fn shut_down(&self) {
        self.application.begin_shutdown().await;
    }
}

fn fixture() -> Fixture {
    let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "wire-device").unwrap();
    let mut init = DeviceDescriptorInit::new(device_id, "Wire iPhone", "iOS Test", DeviceObservedState::Started, 7);
    init.boot_identity = Some("wire-boot".to_owned());
    let device = DeviceDescriptor::new(init).unwrap();
    let adapter = Arc::new(FakeSessionAdapter::new(vec![device.clone()]));
    let tools = Arc::new(LogTools::default());
    let mut configuration = DaemonRuntimeServiceConfiguration::new("daemon-wire-boot", vec![adapter.clone()]);
    configuration.tool_providers = vec![tools.clone()];
    configuration.clock = Arc::new(FakeRuntimeClock::new(0));
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    let runtime = DaemonRuntimeService::new(configuration).unwrap();
    let home = tempfile::tempdir().unwrap();
    let configuration =
        DaemonApplicationConfiguration::new(runtime, home.path().to_path_buf(), home.path().join("device-frames"));
    let application = DaemonApplication::new(configuration);
    Fixture { device, adapter, tools, application, _home: home }
}

fn open_text(request_id: &str, device_id: &str) -> String {
    let version = ProtocolVersion::CURRENT;
    json!({
        "version": {"major": version.major, "minor": version.minor},
        "type": "logs.follow",
        "requestId": request_id,
        "deviceId": device_id,
        "clientKind": "test",
        "clientInstanceId": "log-client",
        "scope": "device",
    })
    .to_string()
}

async fn next_response(outbound: &mut DaemonLogFollowOutbound) -> DaemonLogFollowWireResponse {
    tokio::time::timeout(WAIT, outbound.next()).await.expect("no response").unwrap().expect("the follow ended")
}

fn event(response: &DaemonLogFollowWireResponse) -> Value {
    serde_json::from_str(&response.text).unwrap()
}

async fn expect_end(outbound: &mut DaemonLogFollowOutbound) {
    let end = tokio::time::timeout(WAIT, outbound.next()).await.expect("the follow did not end");
    assert!(matches!(end, Ok(None)), "expected the follow's output to end");
}

fn entry(message: &str) -> LogEntry {
    let mut entry = LogEntry::new(format!("raw {message}"), LogSeverity::Info, message);
    entry.process = Some("Example App".to_owned());
    entry
}

async fn opened(fixture: &Fixture, wire: &DaemonLogFollowWireSession, outbound: &mut DaemonLogFollowOutbound) -> Value {
    wire.receive_text(&open_text("follow-1", fixture.device.device_id.as_str())).await;
    let response = next_response(outbound).await;
    assert!(!response.terminal);
    let opened = event(&response);
    assert_eq!(opened["type"], "logs.opened");
    opened
}

#[tokio::test]
async fn log_follow_resolves_an_automatic_selector_and_emits_the_canonical_session_identity() {
    let fixture = fixture();
    let wire = fixture.wire("selector-log-follow");
    let mut outbound = wire.take_outbound().unwrap();
    assert!(wire.take_outbound().is_none());

    wire.receive_text(&open_text("selector-log-request", "@started")).await;
    let response = next_response(&mut outbound).await;
    assert!(!response.terminal);
    // The event is the contract's own.
    let opened: trail_api::LogFollowOpenedEvent = serde_json::from_str(&response.text).unwrap();
    assert_eq!(opened.r#type, "logs.opened");
    assert_eq!(opened.sequence, 1);
    assert_eq!(opened.correlation_id, "selector-log-request");
    assert_eq!(opened.version, ProtocolVersion::CURRENT);
    assert_eq!(opened.session.device_id, fixture.device.device_id.as_str());
    assert!(!opened.session.session_id.is_empty());
    assert!(opened.session.generation > 0);

    wire.disconnect().await;
    expect_end(&mut outbound).await;
    let snapshot = fixture.only_session();
    assert_eq!(snapshot.device_id, fixture.device.device_id);
    assert_eq!(snapshot.refcount, 0);
    fixture.shut_down().await;
}

#[tokio::test]
async fn entries_and_drops_carry_the_opens_correlation_and_a_close_ends_the_follow() {
    let fixture = fixture();
    let wire = fixture.wire("entries");
    let mut outbound = wire.take_outbound().unwrap();
    let opened = opened(&fixture, &wire, &mut outbound).await;
    assert_eq!(opened["sequence"], 1);
    assert_eq!(opened["scope"], "device");
    assert!(opened.get("applicationId").is_none());
    assert_eq!(fixture.only_session().refcount, 1);

    let feed = fixture.tools.feed();
    feed.send(Ok(LogFollowProviderEvent::Entry(entry("first"))));
    feed.send(Ok(LogFollowProviderEvent::Dropped(LogFollowDrop::new(3, LogFollowDropReason::BufferOverflow).unwrap())));
    let first = event(&next_response(&mut outbound).await);
    assert_eq!(first["type"], "logs.entry");
    assert_eq!(first["sequence"], 2);
    assert_eq!(first["correlationId"], "follow-1");
    assert_eq!(first["entry"]["message"], "first");
    assert_eq!(first["entry"]["raw"], "raw first");
    assert_eq!(first["entry"]["severity"], "info");
    assert_eq!(first["entry"]["process"], "Example App");
    let dropped = event(&next_response(&mut outbound).await);
    assert_eq!(
        dropped,
        json!({
            "version": {"major": 0, "minor": ProtocolVersion::CURRENT.minor},
            "sequence": 3,
            "type": "logs.dropped",
            "correlationId": "follow-1",
            "count": 3,
            "reason": "buffer_overflow",
        })
    );

    wire.receive_text(r#"{"type":"logs.close","requestId":"close-1"}"#).await;
    let closed = next_response(&mut outbound).await;
    assert!(closed.terminal);
    let closed: trail_api::LogFollowClosedEvent = serde_json::from_str(&closed.text).unwrap();
    assert_eq!(closed.sequence, 4);
    assert_eq!(closed.reason, "client_request");
    assert_eq!(closed.correlation_id, "follow-1");
    expect_end(&mut outbound).await;
    assert_eq!(fixture.tools.close_count(), 1);
    let session = fixture.only_session();
    assert_eq!(session.refcount, 0);
    assert!(session.owners.is_empty());
    fixture.shut_down().await;
}

#[tokio::test]
async fn a_source_that_ends_closes_the_follow_as_source_ended() {
    let fixture = fixture();
    let wire = fixture.wire("source-ended");
    let mut outbound = wire.take_outbound().unwrap();
    opened(&fixture, &wire, &mut outbound).await;

    fixture.tools.feed().finish();
    let closed = next_response(&mut outbound).await;
    assert!(closed.terminal);
    let closed = event(&closed);
    assert_eq!(closed["type"], "logs.closed");
    assert_eq!(closed["reason"], "source_ended");
    assert_eq!(closed["sequence"], 2);
    expect_end(&mut outbound).await;
    assert_eq!(fixture.only_session().refcount, 0);
    fixture.shut_down().await;
}

#[tokio::test]
async fn a_source_failure_ends_the_follow_with_its_error() {
    let fixture = fixture();
    let wire = fixture.wire("source-failed");
    let mut outbound = wire.take_outbound().unwrap();
    opened(&fixture, &wire, &mut outbound).await;

    let failure = TrailError::new(TrailErrorCode::HostTransportUnavailable, "The device log stopped.").retryable(true);
    fixture.tools.feed().send(Err(failure));
    let response = next_response(&mut outbound).await;
    assert!(response.terminal);
    let failed: trail_api::LogFollowErrorEvent = serde_json::from_str(&response.text).unwrap();
    assert_eq!(failed.sequence, 2);
    assert_eq!(failed.correlation_id, "follow-1");
    let error = serde_json::to_value(&failed.error).unwrap();
    assert_eq!(error["code"], "host_transport_unavailable");
    assert_eq!(error["message"], "The device log stopped.");
    assert_eq!(error["retryable"], true);
    assert_eq!(error["correlationId"], "follow-1");
    expect_end(&mut outbound).await;
    fixture.tools.wait_until_closed().await;
    assert_eq!(fixture.tools.close_count(), 1);
    assert_eq!(fixture.only_session().refcount, 0);
    fixture.shut_down().await;
}

/// The error a protocol failure ends the follow with, which must be its only message.
async fn protocol_failure(wire: &DaemonLogFollowWireSession, outbound: &mut DaemonLogFollowOutbound) -> Value {
    let response = next_response(outbound).await;
    assert!(response.terminal);
    expect_end(outbound).await;
    let failed = event(&response);
    assert_eq!(failed["type"], "logs.error");
    assert_eq!(failed["sequence"], 1);
    assert_eq!(failed["error"]["code"], "invalid_argument");
    assert_eq!(failed["error"]["message"], "The log follow message did not match the Trail protocol.");
    // Nothing after the end.
    wire.receive_text(r#"{"type":"logs.close","requestId":"late"}"#).await;
    failed
}

fn failed_field(failed: &Value) -> &Value {
    &failed["error"]["details"][0]["value"]
}

#[tokio::test]
async fn protocol_failures_end_the_follow_and_name_what_failed() {
    let fixture = fixture();
    let device_id = fixture.device.device_id.as_str().to_owned();

    let early = fixture.wire("early-close");
    let mut outbound = early.take_outbound().unwrap();
    early.receive_text(r#"{"type":"logs.close","requestId":"early"}"#).await;
    let failed = protocol_failure(&early, &mut outbound).await;
    assert_eq!(failed["error"]["details"], json!([{"key": "field", "value": "message_phase_or_type"}]));
    assert_eq!(failed["correlationId"], "unknown");

    let binary = fixture.wire("binary");
    let mut outbound = binary.take_outbound().unwrap();
    binary.receive_binary().await;
    assert_eq!(failed_field(&protocol_failure(&binary, &mut outbound).await), "frame_type");

    let limited = fixture.wire_limited("limited", 8);
    let mut outbound = limited.take_outbound().unwrap();
    limited.receive_text(&"x".repeat(9)).await;
    assert_eq!(failed_field(&protocol_failure(&limited, &mut outbound).await), "frame_size");

    let garbled = fixture.wire("garbled");
    let mut outbound = garbled.take_outbound().unwrap();
    garbled.receive_text("not json").await;
    assert_eq!(failed_field(&protocol_failure(&garbled, &mut outbound).await), "message");

    let other_version = fixture.wire("other-version");
    let mut outbound = other_version.take_outbound().unwrap();
    let text = open_text("old-client", &device_id).replace(
        &format!("\"minor\":{}", ProtocolVersion::CURRENT.minor),
        &format!("\"minor\":{}", ProtocolVersion::CURRENT.minor - 1),
    );
    other_version.receive_text(&text).await;
    let failed = protocol_failure(&other_version, &mut outbound).await;
    assert_eq!(failed_field(&failed), "open");
    assert_eq!(failed["correlationId"], "old-client");

    let no_scope = fixture.wire("no-scope");
    let mut outbound = no_scope.take_outbound().unwrap();
    no_scope.receive_text(&open_text("no-scope", &device_id).replace(",\"scope\":\"device\"", "")).await;
    let failed = protocol_failure(&no_scope, &mut outbound).await;
    assert_eq!(failed_field(&failed), "message");
    assert_eq!(failed["correlationId"], "unknown");

    let second_open = fixture.wire("second-open");
    let mut outbound = second_open.take_outbound().unwrap();
    opened(&fixture, &second_open, &mut outbound).await;
    second_open.receive_text(&open_text("again", &device_id)).await;
    let response = next_response(&mut outbound).await;
    assert!(response.terminal);
    let failed = event(&response);
    assert_eq!(failed_field(&failed), "message_phase_or_type");
    assert_eq!(failed["correlationId"], "follow-1");
    expect_end(&mut outbound).await;
    assert_eq!(fixture.tools.close_count(), 1);
    fixture.shut_down().await;
}

#[tokio::test]
async fn an_open_leaves_fields_it_does_not_know_alone_and_reads_a_source() {
    let fixture = fixture();
    let wire = fixture.wire("lenient-open");
    let mut outbound = wire.take_outbound().unwrap();
    let mut open: Value = serde_json::from_str(&open_text("lenient", fixture.device.device_id.as_str())).unwrap();
    open["source"] = json!("system");
    open["extra"] = json!(true);
    wire.receive_text(&open.to_string()).await;
    let opened = event(&next_response(&mut outbound).await);
    assert_eq!(opened["type"], "logs.opened");
    assert_eq!(opened["correlationId"], "lenient");
    wire.disconnect().await;
    expect_end(&mut outbound).await;
    fixture.shut_down().await;
}

#[tokio::test]
async fn a_client_leaving_during_the_open_closes_the_late_follow_and_publishes_nothing() {
    let fixture = fixture();
    let create = fixture.adapter.barrier(FakeSessionStage::Create);
    create.close();
    let wire = Arc::new(fixture.wire("leaving-open"));
    let mut outbound = wire.take_outbound().unwrap();
    let opening = tokio::spawn({
        let wire = wire.clone();
        let text = open_text("leaving", fixture.device.device_id.as_str());
        async move { wire.receive_text(&text).await }
    });
    create.wait_for_arrivals(1).await;
    wire.disconnect().await;
    create.open();

    tokio::time::timeout(WAIT, opening).await.expect("the open did not finish").unwrap();
    expect_end(&mut outbound).await;
    assert_eq!(fixture.tools.close_count(), 1);
    let session = fixture.only_session();
    assert_eq!(session.refcount, 0);
    assert!(session.owners.is_empty());
    fixture.shut_down().await;
}

#[tokio::test]
async fn a_cancelled_follow_closes_its_source_and_says_nothing_more() {
    let fixture = fixture();
    let wire = fixture.wire("cancelled");
    let mut outbound = wire.take_outbound().unwrap();
    opened(&fixture, &wire, &mut outbound).await;

    wire.cancel().await;
    expect_end(&mut outbound).await;
    assert_eq!(fixture.tools.close_count(), 1);
    // A second end changes nothing.
    wire.disconnect().await;
    assert_eq!(fixture.tools.close_count(), 1);
    assert_eq!(fixture.only_session().refcount, 0);
    fixture.shut_down().await;
}

#[tokio::test]
async fn a_client_that_stops_reading_ends_with_a_typed_error_instead_of_unbounded_output() {
    let fixture = fixture();
    let wire = fixture.wire("slow-reader");
    let mut outbound = wire.take_outbound().unwrap();
    opened(&fixture, &wire, &mut outbound).await;

    let feed = fixture.tools.feed();
    for index in 0..300 {
        feed.send(Ok(LogFollowProviderEvent::Entry(entry(&format!("line {index}")))));
    }
    fixture.tools.wait_until_closed().await;

    let mut entries = 0;
    let failure = loop {
        match tokio::time::timeout(WAIT, outbound.next()).await.expect("the output stalled") {
            Ok(Some(response)) => {
                assert!(!response.terminal, "the terminal error found room in a full output");
                assert_eq!(event(&response)["type"], "logs.entry");
                entries += 1;
            }
            Ok(None) => panic!("the output ended without saying why"),
            Err(error) => break error,
        }
    };
    assert_eq!(entries, 256);
    assert_eq!(failure.code, TrailErrorCode::DaemonUnavailable);
    assert_eq!(failure.message, "The log follow client could not keep up with the daemon.");
    assert!(failure.retryable);
    assert_eq!(fixture.tools.close_count(), 1);
    assert_eq!(fixture.only_session().refcount, 0);
    fixture.shut_down().await;
}

#[tokio::test]
async fn a_protocol_must_have_a_connection_a_limit_and_the_current_protocol() {
    let fixture = fixture();
    let options = |connection_id: &str, maximum_message_bytes: usize, selected_version: ProtocolVersion| {
        DaemonLogFollowWireSessionOptions {
            application: fixture.application.clone(),
            connection_id: connection_id.to_owned(),
            selected_version,
            client_name: None,
            maximum_message_bytes,
            logger: Logger::new(Area::Daemon, "tests"),
        }
    };
    let failure = |options| DaemonLogFollowWireSession::new(options).err().map(|error| (error.code, error.message));
    let invalid = Some((TrailErrorCode::InvalidArgument, "Invalid log follow connection configuration.".to_owned()));
    assert_eq!(failure(options("", 1, ProtocolVersion::CURRENT)), invalid);
    assert_eq!(failure(options("zero", 0, ProtocolVersion::CURRENT)), invalid);
    assert_eq!(
        failure(options("older", 1, ProtocolVersion { major: 0, minor: 2 })),
        Some((TrailErrorCode::ProtocolMismatch, "Log follow speaks another Trail protocol.".to_owned()))
    );
}
