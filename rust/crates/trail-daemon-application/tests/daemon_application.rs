//! Admission, probes, Session holds and shutdown over a fake device.

use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use async_trait::async_trait;
use tokio_util::sync::CancellationToken;
use trail_base::{DeviceId, DeviceNamespace, TrailErrorCode, TrailResult};
use trail_daemon_application::{
    DaemonApplication, DaemonApplicationConfiguration, DaemonLifecyclePhase, OBSERVER_CLIENT_INSTANCE_ID,
};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_daemon_services::SessionHoldReleaseReason;
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_instance::{
    InstanceControl, InstanceEngine, Instances, LaunchOptions, OpenedInstance, Surface, VerifiedCapture,
};
use trail_runtime::{NormalizedPoint, ScreenGeometry, SessionClientKind, SessionOwnerRequest};
use trail_session::DeviceControlState;
use trail_session::testing::{FakeIdGenerator, FakeRuntimeClock, FakeSessionAdapter, FakeSessionStage};

struct Fixture {
    device: DeviceDescriptor,
    adapter: Arc<FakeSessionAdapter>,
    clock: Arc<FakeRuntimeClock>,
    application: Arc<DaemonApplication>,
    _directory: tempfile::TempDir,
}

impl Fixture {
    fn new() -> Self {
        Self::with_instances(None)
    }

    fn with_instances(instances: Option<Arc<trail_instance::Instances>>) -> Self {
        let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "device").unwrap();
        let mut device = DeviceDescriptorInit::new(device_id, "iPhone", "iOS", DeviceObservedState::Started, 1);
        device.boot_identity = Some("boot-device".to_owned());
        let device = DeviceDescriptor::new(device).unwrap();
        let adapter = Arc::new(FakeSessionAdapter::new(vec![device.clone()]));
        let mut configuration = DaemonRuntimeServiceConfiguration::new("daemon-boot", vec![adapter.clone()]);
        let clock = Arc::new(FakeRuntimeClock::new(0));
        configuration.clock = clock.clone();
        configuration.instances = instances;
        configuration.id_generator = Arc::new(FakeIdGenerator::new());
        let runtime = DaemonRuntimeService::new(configuration).unwrap();
        let directory = tempfile::tempdir().unwrap();
        let application = DaemonApplication::new(DaemonApplicationConfiguration::new(
            runtime,
            directory.path().join("data"),
            directory.path().join("cache"),
        ));
        Self { device, adapter, application, clock, _directory: directory }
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

fn assert_busy(application: &DaemonApplication) {
    let error = application.retire_if_idle().map(|_| ()).unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DaemonUnavailable);
    assert_eq!(error.detail_value("reason"), Some("daemon_busy"));
    assert_eq!(application.lifecycle_phase(), DaemonLifecyclePhase::Accepting);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn admission_and_retirement_cannot_both_win() {
    let fixture = Fixture::new();
    let application = &fixture.application;
    let gate = Arc::new(tokio::sync::Barrier::new(2));
    let request = {
        let gate = gate.clone();
        let application = application.clone();
        tokio::spawn(async move {
            gate.wait().await;
            application.admit_work()
        })
    };
    gate.wait().await;
    let retirement = application.retire_if_idle();
    let shutdown = match request.await.unwrap() {
        Ok(permit) => {
            let error = retirement.map(|_| ()).unwrap_err();
            assert_eq!(error.detail_value("reason"), Some("daemon_busy"));
            assert_busy(application);
            drop(permit);
            application.retire_if_idle().unwrap()
        }
        Err(error) => {
            assert_eq!(error.code, TrailErrorCode::DaemonUnavailable);
            retirement.unwrap()
        }
    };
    assert!(application.admit_work().is_err());
    let second = application.retire_if_idle().unwrap();
    assert_eq!(shutdown.await, second.await);
    assert_eq!(fixture.events(FakeSessionStage::AdapterShutdown), 1);
}

#[tokio::test]
async fn an_opening_then_a_held_session_defers_replacement_until_the_client_closes_it() {
    let fixture = Fixture::new();
    let opening = fixture.adapter.barrier(FakeSessionStage::Create);
    opening.close();
    let application = fixture.application.clone();
    let device = fixture.device.device_id.clone();
    let task =
        tokio::spawn(
            async move { application.open_session_hold("connection", &device, &owner(1, "session.hold")).await },
        );
    opening.wait_for_arrivals(1).await;
    assert_busy(&fixture.application);
    opening.open();
    let hold = task.await.unwrap().unwrap();
    assert_busy(&fixture.application);
    let closed = hold.close(SessionHoldReleaseReason::ClientRequest).await;
    assert_eq!(closed.reason, SessionHoldReleaseReason::ClientRequest);
    fixture.application.retire_if_idle().unwrap().await;
    assert_eq!(fixture.events(FakeSessionStage::Shutdown), 1);
}

#[tokio::test]
async fn only_the_daemons_own_observation_lease_is_passive() {
    let fixture = Fixture::new();
    let application = &fixture.application;
    let device = &fixture.device.device_id;
    let owner = |kind| {
        SessionOwnerRequest::new(kind, OBSERVER_CLIENT_INSTANCE_ID, "settings.observe-changes", "settings", None)
            .unwrap()
    };
    let passive = application.runtime().open_session(device, &owner(SessionClientKind::Daemon)).await.unwrap();
    let client = application.runtime().open_session(device, &owner(SessionClientKind::Desktop)).await.unwrap();
    assert_busy(application);
    client.handle.close();
    let shutdown = application.retire_if_idle().unwrap();
    passive.handle.close();
    shutdown.await;
}

#[tokio::test]
async fn an_agents_reservation_defers_replacement_only_until_its_grace_expires() {
    let fixture = Fixture::new();
    let agent = SessionOwnerRequest::new(SessionClientKind::Mcp, "agent", "session.probe", "probe", None).unwrap();
    let application = &fixture.application;
    assert!(application.probe_session(&fixture.device.device_id, &agent).await.unwrap().released);
    assert!(application.runtime().has_device_control_holders());
    assert_busy(application);
    fixture.clock.advance_by(DeviceControlState::DEFAULT_GRACE_NANOSECONDS);
    assert!(!application.runtime().has_device_control_holders());
    application.retire_if_idle().unwrap().await;
}

/// Opens an app that shows nothing and only ends when discarded.
#[derive(Default)]
struct QuietEngine {
    discards: Arc<AtomicUsize>,
}

struct QuietApp {
    ended: CancellationToken,
    discards: Arc<AtomicUsize>,
}

#[async_trait]
impl InstanceEngine for QuietEngine {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosInstance
    }

    async fn recover(&self) -> TrailResult<()> {
        Ok(())
    }

    async fn open(
        &self,
        _: &Path,
        _: &DeviceId,
        _: LaunchOptions,
        _: CancellationToken,
    ) -> TrailResult<OpenedInstance> {
        Ok(OpenedInstance {
            application_id: "com.example.app".to_owned(),
            engine: "test".to_owned(),
            version: "1".to_owned(),
            offline: false,
            control: Arc::new(QuietApp { ended: CancellationToken::new(), discards: self.discards.clone() }),
        })
    }
}

#[async_trait]
impl InstanceControl for QuietApp {
    fn ended(&self) -> CancellationToken {
        self.ended.clone()
    }

    async fn geometry(&self) -> TrailResult<ScreenGeometry> {
        Err(trail_instance::unavailable("geometry"))
    }

    async fn tree(&self) -> TrailResult<Surface> {
        Err(trail_instance::unavailable("snapshot"))
    }

    async fn screenshot(&self) -> TrailResult<VerifiedCapture> {
        Err(trail_instance::unavailable("take_screenshot"))
    }

    async fn tap(&self, _: &Surface, _: NormalizedPoint) -> TrailResult<()> {
        Err(trail_instance::unavailable("tap"))
    }

    async fn discard(&self) -> TrailResult<()> {
        self.discards.fetch_add(1, Ordering::SeqCst);
        self.ended.cancel();
        Ok(())
    }
}

#[tokio::test]
async fn an_open_app_instance_defers_replacement_until_it_is_discarded() {
    let instances = Instances::new(vec![Arc::new(QuietEngine::default())], Arc::new(FakeRuntimeClock::new(0)));
    let fixture = Fixture::with_instances(Some(instances.clone()));
    let app = instances.open(std::env::temp_dir().join("Example.app")).await.unwrap();
    assert_busy(&fixture.application);
    instances.discard(app.device_id).await.unwrap();
    fixture.application.retire_if_idle().unwrap().await;
}

/// The daemon refuses new work from the moment it starts to stop, before it ends the open apps.
#[tokio::test]
async fn stopping_the_daemon_discards_every_open_app_instance() {
    let engine = Arc::new(QuietEngine::default());
    let instances = Instances::new(vec![engine.clone()], Arc::new(FakeRuntimeClock::new(0)));
    let fixture = Fixture::with_instances(Some(instances.clone()));
    for _ in 0..2 {
        instances.open(std::env::temp_dir().join("Example.app")).await.unwrap();
    }
    let result = fixture.application.begin_shutdown().await;
    assert_eq!(result.runtime_report.cleanup_failures, []);
    assert_eq!(engine.discards.load(Ordering::SeqCst), 2);
    assert_eq!(instances.list(), []);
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
    assert_busy(&fixture.application);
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

    let _permit = fixture.application.admit_work().unwrap();
    assert_busy(&fixture.application);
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
