//! The Session hold protocol of one connection, over a fake device.

use std::sync::Arc;

use trail_api::{
    ErrorCode, ProtocolVersion, SessionAcquiredEvent, SessionErrorEvent, SessionReleasedEvent,
    SessionReleasedEventReason,
};
use trail_base::{DeviceId, DeviceNamespace};
use trail_daemon::wire::{DaemonSessionHoldWireSession, DaemonSessionHoldWireSessionOptions};
use trail_daemon_application::{DaemonApplication, DaemonApplicationConfiguration};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_daemon_services::SessionHoldReleaseReason;
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_logging::{Area, Logger};
use trail_runtime::SessionClientKind;
use trail_session::testing::{FakeIdGenerator, FakeRuntimeClock, FakeSessionAdapter, FakeSessionStage};

struct Fixture {
    device: DeviceDescriptor,
    adapter: Arc<FakeSessionAdapter>,
    application: Arc<DaemonApplication>,
    _directory: tempfile::TempDir,
}

impl Fixture {
    fn new() -> Self {
        let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "wire-device").unwrap();
        let mut device =
            DeviceDescriptorInit::new(device_id, "Wire iPhone", "iOS Test", DeviceObservedState::Started, 1);
        device.boot_identity = Some("wire-boot".to_owned());
        let device = DeviceDescriptor::new(device).unwrap();
        let adapter = Arc::new(FakeSessionAdapter::new(vec![device.clone()]));
        let mut configuration = DaemonRuntimeServiceConfiguration::new("daemon-wire-boot", vec![adapter.clone()]);
        configuration.clock = Arc::new(FakeRuntimeClock::new(0));
        configuration.id_generator = Arc::new(FakeIdGenerator::new());
        let runtime = DaemonRuntimeService::new(configuration).unwrap();
        let directory = tempfile::tempdir().unwrap();
        let application = DaemonApplication::new(DaemonApplicationConfiguration::new(
            runtime,
            directory.path().join("data"),
            directory.path().join("cache"),
        ));
        Self { device, adapter, application, _directory: directory }
    }

    fn options(&self, connection_id: &str) -> DaemonSessionHoldWireSessionOptions {
        DaemonSessionHoldWireSessionOptions {
            application: self.application.clone(),
            connection_id: connection_id.to_owned(),
            selected_version: ProtocolVersion::CURRENT,
            client_name: None,
            through_remote: false,
            maximum_message_bytes: 1_048_576,
            logger: Logger::new(Area::Daemon, "session-hold"),
        }
    }

    fn wire(&self, connection_id: &str) -> DaemonSessionHoldWireSession {
        DaemonSessionHoldWireSession::new(self.options(connection_id)).unwrap()
    }

    fn acquire(&self) -> String {
        serde_json::json!({
            "type": "session.acquire",
            "requestId": "request-acquire",
            "deviceId": self.device.device_id.as_str(),
            "clientKind": "test",
            "clientInstanceId": "wire-tests",
        })
        .to_string()
    }

    fn refcount(&self) -> u64 {
        let sessions = self.application.session_snapshots().unwrap();
        assert_eq!(sessions.len(), 1);
        assert_eq!(sessions[0].owners.len() as u64, sessions[0].refcount as u64);
        sessions[0].refcount as u64
    }
}

fn release(request_id: &str) -> String {
    serde_json::json!({ "type": "session.release", "requestId": request_id }).to_string()
}

#[tokio::test]
async fn a_hold_pings_before_its_first_event_and_releases_with_its_second() {
    let fixture = Fixture::new();
    let wire = fixture.wire("connection-lifecycle");

    let response = wire.receive_text(&fixture.acquire()).await.unwrap().unwrap();
    assert!(!response.terminal);
    let acquired: SessionAcquiredEvent = serde_json::from_str(&response.text).unwrap();
    assert_eq!(acquired.sequence, 1);
    assert_eq!(acquired.correlation_id, "request-acquire");
    assert_eq!(acquired.session.refcount, 1);
    assert_eq!(acquired.version, ProtocolVersion::CURRENT);
    let pings = fixture.adapter.recorded_events().iter().filter(|event| event.stage == FakeSessionStage::Ping).count();
    assert_eq!(pings, 2);

    let response = wire.receive_text(&release("request-release")).await.unwrap().unwrap();
    assert!(response.terminal);
    let released: SessionReleasedEvent = serde_json::from_str(&response.text).unwrap();
    assert_eq!(released.sequence, 2);
    assert_eq!(released.correlation_id, "request-release");
    assert_eq!(released.device_id, fixture.device.device_id.as_str());
    assert_eq!(released.session_id, acquired.session.session_id);
    assert_eq!(released.reason, SessionReleasedEventReason::ClientRequest);
    assert_eq!(fixture.refcount(), 0);
    fixture.application.begin_shutdown().await;
}

#[tokio::test]
async fn a_second_acquire_ends_the_connection_and_releases_its_lease() {
    let fixture = Fixture::new();
    let wire = fixture.wire("connection-one-hold");
    wire.receive_text(&fixture.acquire()).await.unwrap().unwrap();
    assert_eq!(fixture.refcount(), 1);

    let response = wire.receive_text(&fixture.acquire()).await.unwrap().unwrap();
    assert!(response.terminal);
    let failure: SessionErrorEvent = serde_json::from_str(&response.text).unwrap();
    assert_eq!(failure.sequence, 2);
    assert_eq!(failure.error.code, ErrorCode::InvalidArgument);
    assert_eq!(fixture.refcount(), 0);
    assert_eq!(wire.receive_text(&release("late")).await.unwrap(), None);
    fixture.application.begin_shutdown().await;
}

#[tokio::test]
async fn disconnection_and_shutdown_keep_the_first_reason_and_release_once() {
    let fixture = Fixture::new();
    let disconnected = fixture.wire("connection-disconnect");
    disconnected.receive_text(&fixture.acquire()).await.unwrap().unwrap();
    assert_eq!(disconnected.disconnect().await.unwrap().reason, SessionHoldReleaseReason::Disconnected);
    assert_eq!(disconnected.disconnect().await, None);

    let stopped = fixture.wire("connection-shutdown");
    stopped.receive_text(&fixture.acquire()).await.unwrap().unwrap();
    fixture.application.begin_shutdown().await;
    assert_eq!(stopped.cancel().await.unwrap().reason, SessionHoldReleaseReason::DaemonShutdown);
    assert_eq!(stopped.cancel().await, None);
    assert_eq!(fixture.adapter.active_session_count(), 0);
}

#[tokio::test]
async fn a_client_that_leaves_while_acquiring_leaves_no_lease_behind() {
    let fixture = Fixture::new();
    // The Session is warm, so the connection's own ping is the first to wait at the barrier.
    let warm = fixture.wire("connection-warm");
    warm.receive_text(&fixture.acquire()).await.unwrap().unwrap();
    warm.disconnect().await;

    let ping = fixture.adapter.barrier(FakeSessionStage::Ping);
    ping.close();
    let wire = Arc::new(fixture.wire("connection-gone"));
    let (acquiring, request) = (wire.clone(), fixture.acquire());
    let acquire = tokio::spawn(async move { acquiring.receive_text(&request).await });
    ping.wait_for_arrivals(2).await;
    assert_eq!(wire.disconnect().await, None);
    ping.open();
    assert_eq!(acquire.await.unwrap().unwrap(), None);
    assert_eq!(fixture.refcount(), 0);
    fixture.application.begin_shutdown().await;
}

#[tokio::test]
async fn unreadable_first_messages_end_the_connection_with_event_one() {
    let fixture = Fixture::new();
    let ended = async |wire: &DaemonSessionHoldWireSession, text: &str| {
        let response = wire.receive_text(text).await.unwrap().unwrap();
        assert!(response.terminal);
        let event: SessionErrorEvent = serde_json::from_str(&response.text).unwrap();
        assert_eq!(event.sequence, 1);
        assert_eq!(event.version, ProtocolVersion::CURRENT);
        event
    };

    let event = ended(&fixture.wire("connection-first-release"), &release("release-first")).await;
    assert_eq!(event.error.code, ErrorCode::InvalidArgument);
    assert_eq!(event.correlation_id, "connection-first-release");
    let details: Vec<_> =
        event.error.details.iter().map(|detail| (detail.key.as_str(), detail.value.as_str())).collect();
    assert_eq!(details, [("field", "first_message")]);

    let event = ended(&fixture.wire("connection-not-json"), "not json").await;
    assert_eq!(event.error.message, "The WebSocket message did not match the Trail protocol.");
    assert_eq!(event.error.details, []);

    let binary = fixture.wire("connection-binary").receive_binary().await.unwrap().unwrap();
    let event: SessionErrorEvent = serde_json::from_str(&binary.text).unwrap();
    assert_eq!(event.error.message, "Binary WebSocket messages are not supported.");

    let mut options = fixture.options("connection-size");
    options.maximum_message_bytes = 8;
    let event = ended(&DaemonSessionHoldWireSession::new(options).unwrap(), &"x".repeat(9)).await;
    assert_eq!(event.error.message, "The WebSocket message exceeds the allowed size.");
    fixture.application.begin_shutdown().await;
}

#[tokio::test]
async fn an_authenticated_hold_cannot_inject_the_owner_fields_the_daemon_fills() {
    let fixture = Fixture::new();
    let mut request: serde_json::Value = serde_json::from_str(&fixture.acquire()).unwrap();
    request["ownerId"] = "attacker-owner".into();
    request["operation"] = "attacker-operation".into();
    request["claims"] = serde_json::json!(["runnerMaintenance"]);
    let response = fixture.wire("security-owner").receive_text(&request.to_string()).await.unwrap().unwrap();
    assert!(response.terminal);
    let event: SessionErrorEvent = serde_json::from_str(&response.text).unwrap();
    assert_eq!(event.error.code, ErrorCode::InvalidArgument);
    assert!(fixture.application.session_snapshots().unwrap().is_empty());
    fixture.application.begin_shutdown().await;
}

#[tokio::test]
async fn the_owner_carries_the_name_of_the_client_and_what_the_remote_listener_calls_it() {
    let fixture = Fixture::new();
    let mut options = fixture.options("connection-remote");
    options.client_name = Some("Example Client".to_owned());
    options.through_remote = true;
    let wire = DaemonSessionHoldWireSession::new(options).unwrap();
    wire.receive_text(&fixture.acquire()).await.unwrap().unwrap();
    let sessions = fixture.application.session_snapshots().unwrap();
    let owner = &sessions[0].owners[0];
    assert_eq!(owner.client_kind, SessionClientKind::Remote);
    assert_eq!(owner.client_name.as_deref(), Some("Example Client"));
    assert_eq!(owner.operation, "session.hold");
    fixture.application.begin_shutdown().await;
}
