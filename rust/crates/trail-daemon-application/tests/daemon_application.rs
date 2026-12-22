//! Admission, probes, Session holds and shutdown over a fake device.

use std::sync::Arc;

use trail_base::{DeviceId, DeviceNamespace, TrailErrorCode};
use trail_daemon_application::{DaemonApplication, DaemonApplicationConfiguration, DaemonLifecyclePhase};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_daemon_services::SessionHoldReleaseReason;
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_runtime::{SessionClientKind, SessionOwnerRequest};
use trail_session::testing::{FakeIdGenerator, FakeRuntimeClock, FakeSessionAdapter, FakeSessionStage};

struct Fixture {
    device: DeviceDescriptor,
    adapter: Arc<FakeSessionAdapter>,
    application: Arc<DaemonApplication>,
    _directory: tempfile::TempDir,
}

impl Fixture {
    fn new() -> Self {
        let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "device").unwrap();
        let mut device = DeviceDescriptorInit::new(device_id, "iPhone", "iOS", DeviceObservedState::Started, 1);
        device.boot_identity = Some("boot-device".to_owned());
        let device = DeviceDescriptor::new(device).unwrap();
        let adapter = Arc::new(FakeSessionAdapter::new(vec![device.clone()]));
        let mut configuration = DaemonRuntimeServiceConfiguration::new("daemon-boot", vec![adapter.clone()]);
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

    fn events(&self, stage: FakeSessionStage) -> usize {
        self.adapter.recorded_events().iter().filter(|event| event.stage == stage).count()
    }
}

fn owner(index: usize, operation: &str) -> SessionOwnerRequest {
    SessionOwnerRequest::new(
        SessionClientKind::Test,
        format!("daemon-test-{index}"),
        operation,
        format!("correlation-{index}"),
        None,
    )
    .unwrap()
}

#[tokio::test]
async fn health_exposes_one_boot_identity_and_ordered_adapters() {
    let fixture = Fixture::new();
    let health = fixture.application.health().await;
    assert_eq!(health.daemon_boot_id, "daemon-boot");
    assert_eq!(fixture.application.lifecycle_phase(), DaemonLifecyclePhase::Accepting);
    let adapters: Vec<_> = health.adapters.iter().map(|adapter| adapter.adapter_id.as_str()).collect();
    assert_eq!(adapters, ["fake-ios-simulator"]);

    let discovery = fixture.application.discover_devices().await.unwrap();
    assert_eq!(discovery.devices, std::slice::from_ref(&fixture.device));
    assert_eq!(discovery.diagnostics, []);
    fixture.application.begin_shutdown().await;
}

#[tokio::test]
async fn a_finite_probe_pings_snapshots_while_owned_and_releases_before_returning() {
    let fixture = Fixture::new();
    let result =
        fixture.application.probe_session(&fixture.device.device_id, &owner(1, "session.probe")).await.unwrap();
    assert!(result.released);
    assert_eq!(result.session.session_id, result.ping.session_id);
    assert_eq!(result.session.generation, result.ping.generation);
    assert_eq!(result.session.refcount, 1);
    let operations: Vec<_> = result.session.owners.iter().map(|owner| owner.operation.as_str()).collect();
    assert_eq!(operations, ["session.probe"]);

    let after = fixture.application.session_snapshots().unwrap();
    assert_eq!(after[0].refcount, 0);
    assert_eq!(after[0].owners, []);
    assert_eq!(fixture.events(FakeSessionStage::Ping), 2);
    fixture.application.begin_shutdown().await;
}

#[tokio::test]
async fn an_abandoned_probe_releases_its_lease_and_leaves_no_active_resource() {
    let fixture = Fixture::new();
    let hold = fixture
        .application
        .open_session_hold("warm", &fixture.device.device_id, &owner(1, "session.hold"))
        .await
        .unwrap();
    hold.close(SessionHoldReleaseReason::ClientRequest).await;

    let ping = fixture.adapter.barrier(FakeSessionStage::Ping);
    ping.close();
    let (application, device_id) = (fixture.application.clone(), fixture.device.device_id.clone());
    let probe = tokio::spawn(async move { application.probe_session(&device_id, &owner(2, "session.probe")).await });
    ping.wait_for_arrivals(2).await;
    probe.abort();
    ping.open();
    assert!(probe.await.unwrap_err().is_cancelled());

    fixture.application.begin_shutdown().await;
    assert_eq!(fixture.adapter.active_session_count(), 0);
    assert_eq!(fixture.events(FakeSessionStage::Shutdown), 1);
}

#[tokio::test]
async fn a_session_hold_owns_one_handle_and_its_first_close_is_final() {
    let fixture = Fixture::new();
    let hold = fixture
        .application
        .open_session_hold("connection-1", &fixture.device.device_id, &owner(1, "session.hold"))
        .await
        .unwrap();
    assert_eq!(fixture.application.session_snapshots().unwrap()[0].refcount, 1);

    let first = hold.close(SessionHoldReleaseReason::ClientRequest).await;
    let second = hold.close(SessionHoldReleaseReason::DaemonShutdown).await;
    assert_eq!(first, second);
    assert_eq!(first.reason, SessionHoldReleaseReason::ClientRequest);

    let after = fixture.application.session_snapshots().unwrap();
    assert_eq!(after[0].refcount, 0);
    assert_eq!(after[0].owners, []);
    fixture.application.begin_shutdown().await;
}

#[tokio::test]
async fn one_connection_binds_one_hold() {
    let fixture = Fixture::new();
    let device_id = &fixture.device.device_id;
    let _hold = fixture.application.open_session_hold("connection-1", device_id, &owner(1, "session.hold")).await;
    let taken = fixture
        .application
        .open_session_hold("connection-1", device_id, &owner(2, "session.hold"))
        .await
        .map(|_| ())
        .unwrap_err();
    assert_eq!(taken.message, "A Session hold is already bound to this connection.");
    let unnamed =
        fixture.application.open_session_hold("", device_id, &owner(3, "session.hold")).await.map(|_| ()).unwrap_err();
    assert_eq!(unnamed.message, "Session hold connection ID must not be empty.");
    fixture.application.begin_shutdown().await;
}

#[tokio::test]
async fn shutdown_drains_holds_closes_the_runtime_once_and_stops_admission_for_good() {
    let fixture = Fixture::new();
    let hold = fixture
        .application
        .open_session_hold("connection-1", &fixture.device.device_id, &owner(1, "session.hold"))
        .await
        .unwrap();

    let (first, second) = tokio::join!(fixture.application.begin_shutdown(), fixture.application.begin_shutdown());
    assert_eq!(first, second);
    assert_eq!(first.daemon_boot_id, "daemon-boot");
    assert_eq!(fixture.application.lifecycle_phase(), DaemonLifecyclePhase::Stopped);
    fixture.application.wait_until_shutdown_finished().await;
    assert_eq!(
        hold.close(SessionHoldReleaseReason::ClientRequest).await.reason,
        SessionHoldReleaseReason::DaemonShutdown
    );
    assert_eq!(fixture.adapter.active_session_count(), 0);
    assert_eq!(fixture.events(FakeSessionStage::Shutdown), 1);
    assert_eq!(fixture.events(FakeSessionStage::AdapterShutdown), 1);

    let refused =
        fixture.application.probe_session(&fixture.device.device_id, &owner(2, "session.probe")).await.unwrap_err();
    assert_eq!(refused.code, TrailErrorCode::DaemonUnavailable);
}
