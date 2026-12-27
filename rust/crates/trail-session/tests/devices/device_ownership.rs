//! A device is owned from its first Session or boot until it stops or another Trail asks for it.

use std::sync::Arc;

use trail_base::{DeviceId, DeviceNamespace, SharedClock, TrailError, TrailErrorCode};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceDiscoverySnapshot, DeviceObservedState, DeviceReleasePhase,
};
use trail_runtime::{SessionClientKind, SessionLifecycleState, SessionOwnerRequest};
use trail_session::testing::{FakeIdGenerator, FakeRuntimeClock, FakeSessionAdapter, FakeSessionStage, FakeStageFault};
use trail_session::{RuntimeCoordinator, RuntimeCoordinatorConfiguration, RuntimePolicy};

use crate::devices::ownership_registry::RecordingOwnershipRegistry;
use crate::devices::support::owner;
use crate::devices::waiting::eventually;

struct Fixture {
    adapter: Arc<FakeSessionAdapter>,
    clock: Arc<FakeRuntimeClock>,
    registry: Arc<RecordingOwnershipRegistry>,
    runtime: Arc<RuntimeCoordinator>,
    device_id: DeviceId,
}

fn make_device(state: DeviceObservedState) -> DeviceDescriptor {
    let id = DeviceId::new(DeviceNamespace::IosSimulator, "owned-device").unwrap();
    let mut init = DeviceDescriptorInit::new(id, "owned-device", "iOS Test", state, 1);
    init.boot_identity = (state == DeviceObservedState::Started).then(|| "boot-owned-device".to_owned());
    DeviceDescriptor::new(init).unwrap()
}

fn cli_owner(operation: &str) -> SessionOwnerRequest {
    owner(SessionClientKind::Cli, "ownership-tests", operation, &format!("correlation-{operation}"))
}

impl Fixture {
    fn new() -> Self {
        Self::with_device(make_device(DeviceObservedState::Started))
    }

    fn with_device(device: DeviceDescriptor) -> Self {
        let device_id = device.device_id.clone();
        let adapter = Arc::new(FakeSessionAdapter::new(vec![device]));
        let clock = Arc::new(FakeRuntimeClock::new(0));
        let registry = RecordingOwnershipRegistry::new();
        let mut configuration = RuntimeCoordinatorConfiguration::new("daemon-ownership", vec![adapter.clone()]);
        configuration.policy = RuntimePolicy { idle_retention_nanoseconds: 10, ..RuntimePolicy::DEFAULT };
        configuration.clock = clock.clone() as SharedClock;
        configuration.id_generator = Arc::new(FakeIdGenerator::new());
        configuration.ownership = registry.clone();
        let runtime = RuntimeCoordinator::new(configuration).unwrap();
        runtime.start_ownership_watch();
        Self { adapter, clock, registry, runtime, device_id }
    }

    fn owns(&self) -> bool {
        self.registry.owns(&self.device_id)
    }

    /// One Session opened and closed, then retired for idleness: the slot is vacant.
    async fn open_and_idle_out(&self) {
        let handle = self.runtime.open_session(&self.device_id, &cli_owner("idle")).await.unwrap();
        handle.close();
        assert!(self.owns());
        self.clock.advance_by(10);
        self.runtime.retire_idle_sessions();
        self.wait_for_state(None).await;
    }

    fn snapshot(&self, state: DeviceObservedState) -> DeviceDiscoverySnapshot {
        DeviceDiscoverySnapshot::new(vec![make_device(state)], Vec::new())
    }

    /// Waits until the device's Session is in `state` (`None`: no Session, the slot is vacant).
    async fn wait_for_state(&self, state: Option<SessionLifecycleState>) {
        eventually(async || {
            let snapshots = self.runtime.session_snapshots();
            snapshots.iter().find(|snapshot| snapshot.device_id == self.device_id).map(|snapshot| snapshot.state)
                == state
        })
        .await;
    }
}

#[tokio::test]
async fn ownership_outlives_an_idle_session_a_cli_lane_keeps_its_device_between_commands() {
    let fixture = Fixture::new();
    fixture.open_and_idle_out().await;

    assert_eq!(fixture.adapter.active_session_count(), 0);
    assert!(fixture.owns());
    fixture.runtime.shutdown().await;
    assert!(!fixture.owns());
}

#[tokio::test]
async fn an_open_that_never_reached_a_session_keeps_nothing() {
    let fixture = Fixture::new();
    fixture.adapter.set_fault(
        Some(FakeStageFault::new(TrailError::new(TrailErrorCode::DeviceNotReady, "The device is stopped."))),
        FakeSessionStage::Create,
    );

    fixture.runtime.open_session(&fixture.device_id, &cli_owner("failed")).await.unwrap_err();
    fixture.wait_for_state(None).await;

    assert!(!fixture.owns());
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_device_that_stops_outside_trail_takes_the_ownership_kept_without_a_session_with_it() {
    let fixture = Fixture::new();
    fixture.open_and_idle_out().await;

    fixture.adapter.set_live_power_state(Some(DeviceObservedState::Stopped), &fixture.device_id);
    fixture.runtime.retire_sessions_of_stopped_devices().await;

    assert!(!fixture.owns());
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_platform_without_a_power_read_lets_go_when_the_device_observation_reports_it_stopped() {
    let fixture = Fixture::new();
    fixture.open_and_idle_out().await;

    fixture.runtime.release_ownership_of_stopped_devices(&fixture.snapshot(DeviceObservedState::Started)).await;
    assert!(fixture.owns());
    // A snapshot read before a boot finished: the device is up now, so it stays owned.
    fixture.runtime.release_ownership_of_stopped_devices(&fixture.snapshot(DeviceObservedState::Stopped)).await;
    assert!(fixture.owns());
    // The device really stopped.
    fixture.adapter.set_devices(vec![make_device(DeviceObservedState::Stopped)]);
    fixture.runtime.release_ownership_of_stopped_devices(&fixture.snapshot(DeviceObservedState::Stopped)).await;
    assert!(!fixture.owns());
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn asked_by_another_trail_a_device_kept_without_a_session_goes_at_once() {
    let fixture = Fixture::new();
    fixture.open_and_idle_out().await;

    fixture.registry.ask(&fixture.device_id).await;

    assert!(!fixture.owns());
    assert!(fixture.registry.reported_phases().is_empty());
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn asked_by_another_trail_a_ready_session_retires_and_the_device_goes_once_it_ended() {
    let fixture = Fixture::new();
    let handle = fixture.runtime.open_session(&fixture.device_id, &cli_owner("ready")).await.unwrap();
    handle.close();

    fixture.registry.ask(&fixture.device_id).await;

    assert_eq!(fixture.registry.reported_phases(), [DeviceReleasePhase::Retiring]);
    eventually(async || !fixture.owns()).await;
    assert_eq!(fixture.adapter.active_session_count(), 0);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn asked_by_another_trail_a_quarantined_slot_recovers_and_lets_go_even_when_recovery_proves_nothing() {
    let fixture = Fixture::new();
    let handle = fixture.runtime.open_session(&fixture.device_id, &cli_owner("quarantine")).await.unwrap();
    handle.close();
    fixture.adapter.set_teardown_absence_proven(false);
    fixture.adapter.set_recovery_absence_proven(false);
    fixture
        .runtime
        .invalidate_session(&fixture.device_id, TrailError::new(TrailErrorCode::RunnerUnavailable, "injected"));
    fixture.wait_for_state(Some(SessionLifecycleState::Quarantined)).await;
    assert!(fixture.owns());

    fixture.registry.ask(&fixture.device_id).await;

    assert_eq!(fixture.registry.reported_phases(), [DeviceReleasePhase::Recovering]);
    eventually(async || !fixture.owns()).await;
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_request_withdrawn_while_the_session_ends_leaves_the_device_kept_here() {
    let fixture = Fixture::new();
    let handle = fixture.runtime.open_session(&fixture.device_id, &cli_owner("withdrawn")).await.unwrap();
    handle.close();
    let teardown = fixture.adapter.barrier(FakeSessionStage::Shutdown);
    teardown.close();

    fixture.registry.ask(&fixture.device_id).await;
    teardown.wait_for_arrivals(1).await;
    fixture.registry.withdraw(&fixture.device_id);
    teardown.open();
    fixture.wait_for_state(None).await;

    assert!(fixture.owns());
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn the_trail_that_starts_a_device_owns_it_from_boot_starting_a_started_device_takes_nothing() {
    let fixture = Fixture::with_device(make_device(DeviceObservedState::Stopped));

    fixture.runtime.start_device(&fixture.device_id, false).await.unwrap();
    assert!(fixture.owns());
    fixture.runtime.shutdown().await;

    let started = Fixture::new();
    started.runtime.start_device(&started.device_id, false).await.unwrap();
    assert!(!started.owns());
    started.runtime.shutdown().await;
}

#[tokio::test]
async fn starting_a_stopped_device_another_trail_still_holds_takes_it_over() {
    let fixture = Fixture::with_device(make_device(DeviceObservedState::Stopped));
    fixture.registry.set_foreign_holder(&fixture.device_id);

    fixture.runtime.start_device(&fixture.device_id, false).await.unwrap();

    assert_eq!(fixture.registry.release_requests(), std::slice::from_ref(&fixture.device_id));
    assert!(fixture.owns());
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn starting_a_started_device_another_trail_drives_takes_nothing_and_asks_nothing() {
    let fixture = Fixture::new();
    fixture.registry.set_foreign_holder(&fixture.device_id);

    fixture.runtime.start_device(&fixture.device_id, false).await.unwrap();

    assert!(fixture.registry.release_requests().is_empty());
    assert!(!fixture.owns());
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn stopping_a_device_through_trail_lets_it_go() {
    let fixture = Fixture::new();
    fixture.open_and_idle_out().await;

    fixture.runtime.stop_device(&fixture.device_id).await.unwrap();

    assert!(!fixture.owns());
    fixture.runtime.shutdown().await;
}
