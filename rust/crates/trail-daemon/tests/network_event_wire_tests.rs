//! `/v0/network-events` apart from its socket: the open, the traffic's events in order, how the
//! stream ends, and how the Session lease it takes is let go, on a fake device's Session.

use std::sync::Arc;
use std::time::Duration;

use serde_json::{Value, json};
use trail_api::ProtocolVersion;
use trail_base::{DeviceId, DeviceNamespace, TrailErrorCode};
use trail_daemon::wire::{
    DaemonNetworkEventWireResponse, DaemonNetworkEventWireSession, DaemonNetworkEventWireSessionOptions,
};
use trail_daemon_application::{DaemonApplication, DaemonApplicationConfiguration};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_logging::{Area, Logger};
use trail_network::{
    NetworkEvent, NetworkEventBroker, NetworkEventBrokerLimits, NetworkEventStreamCloseReason, NetworkHeaders,
};
use trail_session::testing::{FakeIdGenerator, FakeRuntimeClock, FakeSessionAdapter, FakeSessionStage};

const WAIT: Duration = Duration::from_secs(10);
const LIMIT: usize = 1_024 * 1_024;

struct Fixture {
    device: DeviceDescriptor,
    adapter: Arc<FakeSessionAdapter>,
    broker: Arc<NetworkEventBroker>,
    application: Arc<DaemonApplication>,
    _home: tempfile::TempDir,
}

impl Fixture {
    fn device_id(&self) -> &DeviceId {
        &self.device.device_id
    }

    fn wire(&self, connection_id: &str) -> DaemonNetworkEventWireSession {
        self.wire_limited(connection_id, LIMIT)
    }

    fn wire_limited(&self, connection_id: &str, maximum_message_bytes: usize) -> DaemonNetworkEventWireSession {
        DaemonNetworkEventWireSession::new(DaemonNetworkEventWireSessionOptions {
            application: self.application.clone(),
            connection_id: connection_id.to_owned(),
            selected_version: ProtocolVersion::CURRENT,
            client_name: None,
            maximum_message_bytes,
            logger: Logger::new(Area::Daemon, "tests"),
        })
        .unwrap()
    }

    fn activate(&self, traffic_id: &str) {
        self.broker.activate(self.device_id(), traffic_id).unwrap();
    }

    fn only_session(&self) -> trail_runtime::SessionSnapshot {
        self.application.session_snapshots().unwrap().into_iter().next().expect("no Session")
    }

    async fn shut_down(&self) {
        self.application.begin_shutdown().await;
    }
}

fn fixture(suffix: &str) -> Fixture {
    fixture_with(suffix, NetworkEventBrokerLimits::default())
}

fn fixture_with(suffix: &str, limits: NetworkEventBrokerLimits) -> Fixture {
    let device_id = DeviceId::new(DeviceNamespace::IosSimulator, format!("network-{suffix}")).unwrap();
    let mut init = DeviceDescriptorInit::new(device_id, "Network iPhone", "iOS Test", DeviceObservedState::Started, 1);
    init.boot_identity = Some(format!("network-boot-{suffix}"));
    let device = DeviceDescriptor::new(init).unwrap();
    let adapter = Arc::new(FakeSessionAdapter::new(vec![device.clone()]));
    let mut configuration =
        DaemonRuntimeServiceConfiguration::new(format!("daemon-network-{suffix}"), vec![adapter.clone()]);
    configuration.clock = Arc::new(FakeRuntimeClock::new(0));
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    let runtime = DaemonRuntimeService::new(configuration).unwrap();
    let home = tempfile::tempdir().unwrap();
    let broker = Arc::new(NetworkEventBroker::with_limits(limits).unwrap());
    let mut configuration =
        DaemonApplicationConfiguration::new(runtime, home.path().to_path_buf(), home.path().join("device-frames"));
    configuration.network_event_broker = broker.clone();
    let application = DaemonApplication::new(configuration);
    Fixture { device, adapter, broker, application, _home: home }
}

fn open_text(device_id: &str, traffic_id: &str, request_id: &str) -> String {
    json!({
        "type": "network.events.open",
        "requestId": request_id,
        "deviceId": device_id,
        "trafficId": traffic_id,
        "clientKind": "test",
        "clientInstanceId": "network-wire-tests",
    })
    .to_string()
}

fn close_text(request_id: &str) -> String {
    json!({"type": "network.events.close", "requestId": request_id}).to_string()
}

fn envelope(response: &DaemonNetworkEventWireResponse) -> Value {
    serde_json::from_str(&response.text).unwrap()
}

fn event(flow_id: &str) -> NetworkEvent {
    let headers = NetworkHeaders::from([("content-type".to_owned(), vec!["application/json".to_owned()])]);
    NetworkEvent::response(flow_id, "2026-08-02T12:00:00Z", Some(42), 200, Some("OK".to_owned()), headers, None)
        .unwrap()
}

async fn receive(wire: &DaemonNetworkEventWireSession, text: &str) -> DaemonNetworkEventWireResponse {
    wire.receive_text(text).await.unwrap().expect("no answer")
}

async fn next_event(wire: &DaemonNetworkEventWireSession) -> Option<DaemonNetworkEventWireResponse> {
    tokio::time::timeout(WAIT, wire.next_event()).await.expect("no event").unwrap()
}

async fn open(fixture: &Fixture, wire: &DaemonNetworkEventWireSession, traffic_id: &str) -> Value {
    let response = receive(wire, &open_text(fixture.device_id().as_str(), traffic_id, "request-open")).await;
    assert!(!response.terminal);
    let opened = envelope(&response);
    assert_eq!(opened["type"], "network.events.opened");
    opened
}

#[tokio::test]
async fn open_event_and_close_are_ordered_and_share_one_owned_session() {
    let fixture = fixture("lifecycle");
    fixture.activate("traffic-lifecycle");
    let wire = fixture.wire("network-lifecycle");

    let opened_response = receive(&wire, &open_text("@started", "traffic-lifecycle", "request-open")).await;
    let opened = envelope(&opened_response);
    assert!(!opened_response.terminal);
    assert_eq!(opened["type"], "network.events.opened");
    assert_eq!(opened["sequence"], 1);
    assert_eq!(opened["correlationId"], "request-open");
    assert_eq!(opened["deviceId"], fixture.device_id().as_str());
    assert_eq!(opened["trafficId"], "traffic-lifecycle");
    assert!(opened["streamId"].as_str().is_some_and(|id| id.starts_with("network-stream-")));
    assert!(opened["sessionId"].is_string());
    assert!(opened["generation"].as_u64().is_some_and(|generation| generation > 0));
    assert_eq!(
        opened["version"],
        json!({"major": ProtocolVersion::CURRENT.major, "minor": ProtocolVersion::CURRENT.minor})
    );

    let owned = fixture.only_session();
    assert_eq!(owned.refcount, 1);
    assert_eq!(owned.owners.len(), 1);
    assert_eq!(owned.owners[0].operation, "tools.network.events");

    let published = event("flow-lifecycle");
    fixture.broker.publish(&published, fixture.device_id(), "traffic-lifecycle").unwrap();
    let event_response = next_event(&wire).await.unwrap();
    let delivered = envelope(&event_response);
    assert!(!event_response.terminal);
    assert_eq!(delivered["type"], "network.events.event");
    assert_eq!(delivered["sequence"], 2);
    assert_eq!(delivered["streamId"], opened["streamId"]);
    assert_eq!(delivered["correlationId"], "request-open");
    assert_eq!(delivered["event"], serde_json::to_value(&published).unwrap());

    let close_response = receive(&wire, &close_text("request-close")).await;
    let closed = envelope(&close_response);
    assert!(close_response.terminal);
    assert_eq!(closed["type"], "network.events.closed");
    assert_eq!(closed["sequence"], 3);
    assert_eq!(closed["correlationId"], "request-close");
    assert_eq!(closed["streamId"], opened["streamId"]);
    assert_eq!(closed["deviceId"], fixture.device_id().as_str());
    assert_eq!(closed["trafficId"], "traffic-lifecycle");
    assert_eq!(closed["reason"], NetworkEventStreamCloseReason::ClientRequest.as_str());

    let released = fixture.only_session();
    assert_eq!(released.refcount, 0);
    assert!(released.owners.is_empty());
    assert!(next_event(&wire).await.is_none());
    fixture.shut_down().await;
}

#[tokio::test]
async fn a_protocol_error_after_the_open_carries_the_stream_identity_and_releases_its_lease() {
    let fixture = fixture("post-open-error");
    fixture.activate("traffic-error");
    let wire = fixture.wire("network-error");
    let opened = open(&fixture, &wire, "traffic-error").await;

    let response = receive(&wire, r#"{"type":"network.events.unknown","requestId":"invalid"}"#).await;
    let failure = envelope(&response);
    assert!(response.terminal);
    assert_eq!(failure["type"], "network.events.error");
    assert_eq!(failure["sequence"], 2);
    assert_eq!(failure["streamId"], opened["streamId"]);
    assert_eq!(failure["deviceId"], fixture.device_id().as_str());
    assert_eq!(failure["trafficId"], "traffic-error");
    assert_eq!(
        failure["error"],
        json!({"code": "invalid_argument", "message": "The Network event message is invalid.", "retryable": false})
    );

    let released = fixture.only_session();
    assert_eq!(released.refcount, 0);
    assert!(released.owners.is_empty());
    fixture.shut_down().await;
}

#[tokio::test]
async fn an_error_before_the_open_names_no_stream_and_takes_no_session() {
    let fixture = fixture("pre-open-error");
    let wire = fixture.wire("network-pre-error");

    let response = receive(&wire, &close_text("too-early")).await;
    let failure = envelope(&response);
    assert!(response.terminal);
    assert_eq!(failure["type"], "network.events.error");
    assert_eq!(failure["sequence"], 1);
    for key in ["streamId", "deviceId", "trafficId"] {
        assert!(failure.get(key).is_none(), "{key}");
    }
    assert_eq!(failure["error"]["code"], "invalid_argument");
    // Nothing named the request yet: the connection stands for it.
    assert_eq!(failure["correlationId"], "network-pre-error");
    assert!(fixture.application.session_snapshots().unwrap().is_empty());
    // Nothing more after the end.
    assert!(wire.receive_text(&close_text("late")).await.unwrap().is_none());
    fixture.shut_down().await;
}

#[tokio::test]
async fn a_disconnect_closes_the_stream_and_its_lease_exactly_once() {
    let fixture = fixture("disconnect");
    fixture.activate("traffic-disconnect");
    let wire = fixture.wire("network-disconnect");
    open(&fixture, &wire, "traffic-disconnect").await;

    wire.disconnect().await;
    wire.disconnect().await;

    let released = fixture.only_session();
    assert_eq!(released.refcount, 0);
    assert!(released.owners.is_empty());
    assert!(next_event(&wire).await.is_none());
    fixture.shut_down().await;
    let shutdowns =
        fixture.adapter.recorded_events().iter().filter(|event| event.stage == FakeSessionStage::Shutdown).count();
    assert_eq!(shutdowns, 1);
}

#[tokio::test]
async fn a_traffic_that_stops_closes_the_stream_with_its_reason() {
    let fixture = fixture("traffic-stop");
    fixture.activate("traffic-stop");
    let wire = fixture.wire("network-traffic-stop");
    let opened = open(&fixture, &wire, "traffic-stop").await;

    fixture.broker.close_traffic(fixture.device_id(), "traffic-stop", NetworkEventStreamCloseReason::TrafficStopped);
    let response = next_event(&wire).await.unwrap();
    assert!(response.terminal);
    let closed = envelope(&response);
    assert_eq!(closed["type"], "network.events.closed");
    assert_eq!(closed["sequence"], 2);
    assert_eq!(closed["reason"], "trafficStopped");
    assert_eq!(closed["streamId"], opened["streamId"]);
    assert_eq!(fixture.only_session().refcount, 0);
    assert!(next_event(&wire).await.is_none());
    fixture.shut_down().await;
}

#[tokio::test]
async fn a_stream_that_falls_behind_reads_how_many_events_it_lost() {
    let limits = NetworkEventBrokerLimits { maximum_events_per_subscriber: 1, ..NetworkEventBrokerLimits::default() };
    let fixture = fixture_with("overflow", limits);
    fixture.activate("traffic-overflow");
    let wire = fixture.wire("network-overflow");
    open(&fixture, &wire, "traffic-overflow").await;

    for flow in ["flow-1", "flow-2", "flow-3"] {
        fixture.broker.publish(&event(flow), fixture.device_id(), "traffic-overflow").unwrap();
    }
    let dropped = envelope(&next_event(&wire).await.unwrap());
    assert_eq!(dropped["type"], "network.events.dropped");
    assert_eq!(dropped["sequence"], 2);
    assert_eq!(dropped["count"], 2);
    assert_eq!(dropped["trafficId"], "traffic-overflow");
    let kept = envelope(&next_event(&wire).await.unwrap());
    assert_eq!(kept["sequence"], 3);
    assert_eq!(kept["event"]["flowId"], "flow-3");
    wire.disconnect().await;
    fixture.shut_down().await;
}

#[tokio::test]
async fn an_event_reader_that_waits_for_the_open_gets_the_streams_events() {
    let fixture = fixture("early-reader");
    fixture.activate("traffic-early");
    let wire = Arc::new(fixture.wire("network-early-reader"));
    let reader = tokio::spawn({
        let wire = wire.clone();
        async move { wire.next_event().await }
    });
    for _ in 0..16 {
        tokio::task::yield_now().await;
    }
    assert!(!reader.is_finished());

    open(&fixture, &wire, "traffic-early").await;
    fixture.broker.publish(&event("flow-early"), fixture.device_id(), "traffic-early").unwrap();
    let response = tokio::time::timeout(WAIT, reader).await.unwrap().unwrap().unwrap().unwrap();
    assert_eq!(envelope(&response)["event"]["flowId"], "flow-early");
    wire.disconnect().await;
    fixture.shut_down().await;
}

#[tokio::test]
async fn an_event_reader_waiting_for_an_open_that_never_comes_ends_with_the_connection() {
    let fixture = fixture("abandoned-reader");
    let wire = Arc::new(fixture.wire("network-abandoned-reader"));
    let reader = tokio::spawn({
        let wire = wire.clone();
        async move { wire.next_event().await }
    });
    for _ in 0..16 {
        tokio::task::yield_now().await;
    }
    wire.disconnect().await;
    assert!(tokio::time::timeout(WAIT, reader).await.unwrap().unwrap().unwrap().is_none());
    fixture.shut_down().await;
}

/// The error a failure ends the stream with, which must be its only message.
async fn failure(wire: &DaemonNetworkEventWireSession, text: &str) -> Value {
    let response = receive(wire, text).await;
    assert!(response.terminal);
    let failed = envelope(&response);
    assert_eq!(failed["type"], "network.events.error");
    assert_eq!(failed["sequence"], 1);
    assert!(wire.receive_text(&close_text("late")).await.unwrap().is_none());
    failed
}

fn invalid() -> Value {
    json!({"code": "invalid_argument", "message": "The Network event message is invalid.", "retryable": false})
}

#[tokio::test]
async fn a_message_the_protocol_refuses_ends_the_stream_before_it_opens() {
    let fixture = fixture("refusals");
    fixture.activate("traffic-refusals");
    let device_id = fixture.device_id().as_str().to_owned();

    let garbled = fixture.wire("network-garbled");
    assert_eq!(failure(&garbled, "not json").await["error"], invalid());

    let other_first = fixture.wire("network-other-first");
    assert_eq!(failure(&other_first, r#"{"type":"network.events.event"}"#).await["error"], invalid());

    // Large enough for the answer, too small for the message.
    let limited = fixture.wire_limited("network-limited", 400);
    assert_eq!(failure(&limited, &"x".repeat(401)).await["error"], invalid());

    let binary = fixture.wire("network-binary");
    let response = binary.receive_binary().await.unwrap().unwrap();
    assert!(response.terminal);
    assert_eq!(envelope(&response)["error"], invalid());

    // A request id with spaces around it is refused before it names the request.
    let padded = fixture.wire("network-padded");
    let failed = failure(&padded, &open_text(&device_id, "traffic-refusals", " request ")).await;
    assert_eq!(failed["error"], invalid());
    assert_eq!(failed["correlationId"], "network-padded");

    let long = fixture.wire("network-long");
    let failed = failure(&long, &open_text(&device_id, &"t".repeat(513), "request-long")).await;
    assert_eq!(failed["error"], invalid());

    // The daemon's own kind never comes from the wire; the request is named by then.
    let daemon = fixture.wire("network-daemon-kind");
    let text = open_text(&device_id, "traffic-refusals", "request-daemon").replace("\"test\"", "\"daemon\"");
    let failed = failure(&daemon, &text).await;
    assert_eq!(failed["error"], invalid());
    assert_eq!(failed["correlationId"], "request-daemon");

    let missing = fixture.wire("network-missing-field");
    let text =
        open_text(&device_id, "traffic-refusals", "request-missing").replace(",\"trafficId\":\"traffic-refusals\"", "");
    assert_eq!(failure(&missing, &text).await["error"], invalid());

    assert!(fixture.application.session_snapshots().unwrap().is_empty());
    fixture.shut_down().await;
}

#[tokio::test]
async fn an_open_leaves_fields_it_does_not_know_alone_and_takes_a_remote_client() {
    let fixture = fixture("lenient");
    fixture.activate("traffic-lenient");
    let wire = fixture.wire("network-lenient");
    let mut open: Value =
        serde_json::from_str(&open_text(fixture.device_id().as_str(), "traffic-lenient", "request-lenient")).unwrap();
    open["clientKind"] = json!("remote");
    open["extra"] = json!({"nested": true});
    let opened = envelope(&receive(&wire, &open.to_string()).await);
    assert_eq!(opened["type"], "network.events.opened");
    assert_eq!(opened["correlationId"], "request-lenient");
    wire.disconnect().await;
    fixture.shut_down().await;
}

#[tokio::test]
async fn a_traffic_that_is_not_active_is_refused_and_its_session_let_go() {
    let fixture = fixture("inactive");
    let wire = fixture.wire("network-inactive");
    let response =
        receive(&wire, &open_text(fixture.device_id().as_str(), "traffic-missing", "request-inactive")).await;
    assert!(response.terminal);
    let failed = envelope(&response);
    assert_eq!(failed["sequence"], 1);
    assert_eq!(failed["correlationId"], "request-inactive");
    assert_eq!(
        failed["error"],
        json!({"code": "target_not_found", "message": "The Network traffic is not active.", "retryable": false})
    );
    assert!(failed.get("streamId").is_none());
    assert_eq!(fixture.only_session().refcount, 0);
    fixture.shut_down().await;
}

#[tokio::test]
async fn a_client_leaving_during_the_open_closes_the_late_stream_and_publishes_nothing() {
    let fixture = fixture("leaving");
    fixture.activate("traffic-leaving");
    let create = fixture.adapter.barrier(FakeSessionStage::Create);
    create.close();
    let wire = Arc::new(fixture.wire("network-leaving"));
    let opening = tokio::spawn({
        let wire = wire.clone();
        let text = open_text(fixture.device_id().as_str(), "traffic-leaving", "request-leaving");
        async move { wire.receive_text(&text).await }
    });
    create.wait_for_arrivals(1).await;
    wire.disconnect().await;
    create.open();

    let answered = tokio::time::timeout(WAIT, opening).await.expect("the open did not finish").unwrap().unwrap();
    // The open ends refused; nobody reads that answer any more.
    let refused = envelope(&answered.expect("no answer"));
    assert_eq!(refused["type"], "network.events.error");
    assert_eq!(refused["error"]["code"], "daemon_unavailable");
    assert_eq!(refused["error"]["message"], "The daemon stopped admission while opening Network events.");
    let session = fixture.only_session();
    assert_eq!(session.refcount, 0);
    assert!(session.owners.is_empty());
    // Nothing more comes on the ended stream.
    fixture.broker.publish(&event("flow-after"), fixture.device_id(), "traffic-leaving").unwrap();
    assert!(next_event(&wire).await.is_none());
    fixture.shut_down().await;
}

#[tokio::test]
async fn an_answer_too_large_for_the_message_limit_fails_the_stream_and_releases_its_lease() {
    let fixture = fixture("tiny-limit");
    fixture.activate("traffic-tiny");
    let text = open_text(fixture.device_id().as_str(), "traffic-tiny", "request-tiny");
    let wire = fixture.wire_limited("network-tiny", text.len());

    let failure = wire.receive_text(&text).await.expect_err("an answer fit the limit");
    assert_eq!(failure.code, TrailErrorCode::Internal);
    assert_eq!(failure.message, "Network event encoding exceeded its limit.");
    assert_eq!(fixture.only_session().refcount, 0);
    assert!(next_event(&wire).await.is_none());
    fixture.shut_down().await;
}

#[tokio::test]
async fn a_shutdown_ends_an_open_stream() {
    let fixture = fixture("shutdown");
    fixture.activate("traffic-shutdown");
    let wire = fixture.wire("network-shutdown");
    open(&fixture, &wire, "traffic-shutdown").await;

    fixture.shut_down().await;
    let response = next_event(&wire).await.unwrap();
    assert!(response.terminal);
    assert_eq!(envelope(&response)["reason"], "daemonShutdown");
    assert!(fixture.broker.subscribe(fixture.device_id(), "traffic-shutdown").is_err());
}

#[tokio::test]
async fn a_protocol_must_have_a_connection_a_limit_and_the_current_protocol() {
    let fixture = fixture("constructor");
    let failure = |connection_id: &str, maximum_message_bytes: usize, selected_version: ProtocolVersion| {
        DaemonNetworkEventWireSession::new(DaemonNetworkEventWireSessionOptions {
            application: fixture.application.clone(),
            connection_id: connection_id.to_owned(),
            selected_version,
            client_name: None,
            maximum_message_bytes,
            logger: Logger::new(Area::Daemon, "tests"),
        })
        .err()
        .map(|error| (error.code, error.message))
    };
    let invalid = Some((TrailErrorCode::InvalidArgument, "Network event wire config is invalid.".to_owned()));
    assert_eq!(failure("", 1, ProtocolVersion::CURRENT), invalid);
    assert_eq!(failure("zero", 0, ProtocolVersion::CURRENT), invalid);
    assert_eq!(
        failure("older", 1, ProtocolVersion { major: 0, minor: 2 }),
        Some((TrailErrorCode::ProtocolMismatch, "Network event streams speak another Trail protocol.".to_owned()))
    );
}
