use std::collections::HashMap;
use std::sync::Arc;

use tokio::task::{JoinHandle, JoinSet};
use trail_base::{DeviceId, DeviceNamespace, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_device::DeviceDescriptor;
use trail_runtime::SessionOwnerRequest;
use trail_session::testing::{
    FakeIdGenerator, FakeRuntimeClock, FakeSessionAdapter, FakeSessionSetupJournalAction, FakeSessionSetupJournalEntry,
    FakeSessionSetupResource, FakeSessionStage, FakeStageBarrier, FakeStageFault,
};
use trail_session::{RuntimeCoordinator, RuntimeCoordinatorConfiguration, RuntimePolicy, SessionHandle};

use crate::lifecycle::helpers::{named_device, suffixed_owner};

#[tokio::test]
async fn every_setup_failure_rolls_back_in_reverse_and_permits_a_clean_retry() {
    for case in setup_failure_cases() {
        let fixture = Fixture::make(&["rollback"]);
        let device_id = fixture.devices[0].device_id.clone();
        case.inject(&fixture.adapter);
        let name = case.name();

        let failure = open_failure(&fixture.runtime, &device_id, &owner("failed")).await;
        assert_eq!(failure, Some(case.expected_code), "{name}");
        assert_eq!(fixture.runtime.session_snapshots(), [], "{name}");
        assert_eq!(fixture.adapter.active_session_count(), 0, "{name}");
        assert_eq!(fixture.adapter.active_setup_resource_count(None), 0, "{name}");

        let failed_journal = fixture.adapter.recorded_setup_journal();
        assert_eq!(normalized_journal(&failed_journal), case.expected_journal, "{name}");

        case.clear(&fixture.adapter);
        let retry = fixture.runtime.open_session(&device_id, &owner("retry")).await.unwrap();
        assert_eq!(retry.access().generation(), 2, "{name}");
        assert_eq!(fixture.adapter.active_session_count(), 1, "{name}");
        assert_eq!(
            fixture.adapter.active_setup_resource_count(Some(&device_id)),
            FakeSessionSetupResource::ALL.len(),
            "{name}"
        );
        retry.close();

        let report = fixture.runtime.shutdown().await;
        assert!(report.cleanup_failures.is_empty(), "{name}");
        assert_eq!(fixture.adapter.active_session_count(), 0, "{name}");
        assert_eq!(fixture.adapter.active_setup_resource_count(None), 0, "{name}");
    }
}

#[tokio::test]
async fn invalidation_admitted_before_acquire_fences_until_teardown_completes() {
    let fixture = Fixture::make(&["invalidate-first"]);
    let device_id = fixture.devices[0].device_id.clone();
    let old = fixture.runtime.open_session(&device_id, &owner("old")).await.unwrap();
    let old_session_id = old.access().session_id().to_owned();
    let shutdown = fixture.adapter.barrier(FakeSessionStage::Shutdown);
    shutdown.close();

    fixture.runtime.invalidate_session(&device_id, invalidation_reason());
    shutdown.wait_for_arrivals(1).await;

    let acquire_started = Arc::new(FakeStageBarrier::default());
    let replacement_task = {
        let (runtime, device_id, started) = (fixture.runtime.clone(), device_id.clone(), acquire_started.clone());
        tokio::spawn(async move {
            started.arrive_and_wait().await;
            runtime.open_session(&device_id, &owner("replacement")).await
        })
    };
    acquire_started.wait_for_arrivals(1).await;

    assert_eq!(fixture.adapter.active_session_count(), 1);
    assert_eq!(fixture.adapter.create_count(), 1);
    assert_eq!(teardowns_of(&fixture.adapter, &old_session_id), 1);

    shutdown.open();
    let replacement = replacement_task.await.unwrap().unwrap();
    assert_eq!(replacement.access().generation(), old.access().generation() + 1);
    assert_eq!(fixture.adapter.active_session_count(), 1);
    assert_eq!(fixture.adapter.create_count(), 2);

    old.close();
    let snapshot = fixture.runtime.session_snapshots().into_iter().next().unwrap();
    assert_eq!(snapshot.session_id, replacement.access().session_id());
    assert_eq!(snapshot.refcount, 1);
    assert_eq!(snapshot.stale_release_count, 1);

    replacement.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn acquire_admitted_before_invalidation_is_fenced_as_one_old_generation() {
    let fixture = Fixture::make(&["acquire-first"]);
    let device_id = fixture.devices[0].device_id.clone();
    let first = fixture.runtime.open_session(&device_id, &owner("first")).await.unwrap();
    let invalidate_gate = Arc::new(FakeStageBarrier::new(false));
    let invalidation = {
        let (runtime, device_id, gate) = (fixture.runtime.clone(), device_id.clone(), invalidate_gate.clone());
        tokio::spawn(async move {
            gate.arrive_and_wait().await;
            runtime.invalidate_session(&device_id, invalidation_reason());
        })
    };
    invalidate_gate.wait_for_arrivals(1).await;

    let second = fixture.runtime.open_session(&device_id, &owner("second")).await.unwrap();
    assert_eq!(second.access().session_id(), first.access().session_id());
    assert_eq!(second.access().generation(), first.access().generation());

    let shutdown = fixture.adapter.barrier(FakeSessionStage::Shutdown);
    shutdown.close();
    invalidate_gate.open();
    invalidation.await.unwrap();
    shutdown.wait_for_arrivals(1).await;

    let replacement_task = spawn_open(&fixture.runtime, &device_id, "replacement");
    assert_eq!(fixture.adapter.active_session_count(), 1);
    assert_eq!(fixture.adapter.create_count(), 1);

    shutdown.open();
    let replacement = replacement_task.await.unwrap().unwrap();
    assert_eq!(replacement.access().generation(), first.access().generation() + 1);
    assert_eq!(fixture.adapter.active_session_count(), 1);

    first.close();
    second.close();
    let snapshot = fixture.runtime.session_snapshots().into_iter().next().unwrap();
    assert_eq!(snapshot.session_id, replacement.access().session_id());
    assert_eq!(snapshot.refcount, 1);
    assert_eq!(snapshot.stale_release_count, 2);

    replacement.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn idle_sweep_admitted_before_acquire_blocks_the_next_generation() {
    let fixture = Fixture::with_idle_retention(&["sweep-first"], 10);
    let device_id = fixture.devices[0].device_id.clone();
    let old = fixture.runtime.open_session(&device_id, &owner("old")).await.unwrap();
    old.close();
    fixture.clock.advance_by(10);

    let shutdown = fixture.adapter.barrier(FakeSessionStage::Shutdown);
    shutdown.close();
    fixture.runtime.retire_idle_sessions();
    shutdown.wait_for_arrivals(1).await;

    let replacement_task = spawn_open(&fixture.runtime, &device_id, "replacement");
    assert_eq!(fixture.adapter.active_session_count(), 1);
    assert_eq!(fixture.adapter.create_count(), 1);

    shutdown.open();
    let replacement = replacement_task.await.unwrap().unwrap();
    assert_eq!(replacement.access().generation(), old.access().generation() + 1);
    assert_eq!(fixture.adapter.active_session_count(), 1);

    replacement.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn acquire_admitted_before_idle_sweep_preserves_the_current_generation() {
    let fixture = Fixture::with_idle_retention(&["acquire-before-sweep"], 10);
    let device_id = fixture.devices[0].device_id.clone();
    let first = fixture.runtime.open_session(&device_id, &owner("first")).await.unwrap();
    first.close();
    fixture.clock.advance_by(10);

    let sweep_gate = Arc::new(FakeStageBarrier::new(false));
    let sweep = {
        let (runtime, gate) = (fixture.runtime.clone(), sweep_gate.clone());
        tokio::spawn(async move {
            gate.arrive_and_wait().await;
            runtime.retire_idle_sessions();
        })
    };
    sweep_gate.wait_for_arrivals(1).await;

    let acquired = fixture.runtime.open_session(&device_id, &owner("acquired")).await.unwrap();
    sweep_gate.open();
    sweep.await.unwrap();

    assert_eq!(acquired.access().session_id(), first.access().session_id());
    assert_eq!(acquired.access().generation(), first.access().generation());
    assert_eq!(fixture.adapter.create_count(), 1);
    assert!(fixture.adapter.recorded_events().iter().all(|event| event.stage != FakeSessionStage::Shutdown));
    let snapshot = fixture.runtime.session_snapshots().into_iter().next().unwrap();
    assert_eq!(snapshot.refcount, 1);
    assert_eq!(snapshot.owners.len(), 1);

    acquired.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn repeated_teardown_is_idempotent_and_does_not_disturb_device_b() {
    let fixture = Fixture::make(&["A", "B"]);
    let device_a = fixture.devices[0].device_id.clone();
    let device_b = fixture.devices[1].device_id.clone();
    let handle_a = Arc::new(fixture.runtime.open_session(&device_a, &owner("A-old")).await.unwrap());
    let first_a_session_id = handle_a.access().session_id().to_owned();
    let handle_b = fixture.runtime.open_session(&device_b, &owner("B")).await.unwrap();

    let shutdown = fixture.adapter.barrier(FakeSessionStage::Shutdown);
    shutdown.close();
    let mut invalidations = JoinSet::new();
    for _ in 0..64 {
        let (runtime, device_a) = (fixture.runtime.clone(), device_a.clone());
        invalidations.spawn(async move { runtime.invalidate_session(&device_a, invalidation_reason()) });
    }
    while let Some(joined) = invalidations.join_next().await {
        joined.unwrap();
    }
    shutdown.wait_for_arrivals(1).await;
    let mut closes = JoinSet::new();
    for _ in 0..64 {
        let handle_a = handle_a.clone();
        closes.spawn(async move { handle_a.close() });
    }
    while let Some(joined) = closes.join_next().await {
        joined.unwrap();
    }

    assert_eq!(fixture.adapter.active_session_count(), 2);
    assert_eq!(teardowns_of(&fixture.adapter, &first_a_session_id), 1);
    assert!(
        !fixture
            .adapter
            .recorded_events()
            .iter()
            .any(|event| event.stage == FakeSessionStage::Shutdown && event.device_id.as_ref() == Some(&device_b))
    );
    handle_b.access().ping().await.unwrap();

    let replacement_task = spawn_open(&fixture.runtime, &device_a, "A-replacement");
    shutdown.open();
    let replacement_a = replacement_task.await.unwrap().unwrap();
    assert_eq!(replacement_a.access().generation(), handle_a.access().generation() + 1);
    assert_eq!(fixture.adapter.active_session_count(), 2);
    assert_eq!(fixture.adapter.active_setup_resource_count(Some(&device_a)), FakeSessionSetupResource::ALL.len());

    let first_a_cleanup: Vec<FakeSessionSetupJournalEntry> = fixture
        .adapter
        .recorded_setup_journal()
        .into_iter()
        .filter(|entry| {
            entry.session_id == first_a_session_id && entry.action == FakeSessionSetupJournalAction::RolledBack
        })
        .collect();
    let cleaned: Vec<FakeSessionSetupResource> = first_a_cleanup.iter().map(|entry| entry.resource).collect();
    let mut reversed = FakeSessionSetupResource::ALL;
    reversed.reverse();
    assert_eq!(cleaned, reversed);
    let mut per_resource: HashMap<FakeSessionSetupResource, usize> = HashMap::new();
    for entry in &first_a_cleanup {
        *per_resource.entry(entry.resource).or_default() += 1;
    }
    assert!(per_resource.values().all(|count| *count == 1));

    replacement_a.close();

    // The replacement handle is closed by now; its Session identity is still readable.
    let live_snapshots = fixture.runtime.session_snapshots();
    let snapshot_a = live_snapshots.iter().find(|snapshot| snapshot.device_id == device_a).unwrap();
    let snapshot_b = live_snapshots.iter().find(|snapshot| snapshot.device_id == device_b).unwrap();
    assert_eq!(snapshot_a.session_id, replacement_a.access().session_id());
    assert_eq!(snapshot_a.refcount, 0);
    assert!(snapshot_a.owners.is_empty());
    assert!(snapshot_a.claims.is_empty());
    assert_eq!(snapshot_b.session_id, handle_b.access().session_id());
    assert_eq!(snapshot_b.refcount, 1);
    assert_eq!(snapshot_b.owners.len(), 1);
    handle_b.access().ping().await.unwrap();

    handle_b.close();
    let mut shutdowns = JoinSet::new();
    for _ in 0..32 {
        let runtime = fixture.runtime.clone();
        shutdowns.spawn(async move { runtime.shutdown().await });
    }
    let mut reports = Vec::new();
    while let Some(report) = shutdowns.join_next().await {
        reports.push(report.unwrap());
    }

    assert_eq!(reports.len(), 32);
    assert!(reports.iter().all(|report| report.cleanup_failures.is_empty()));
    assert!(fixture.runtime.session_snapshots().is_empty());
    assert_eq!(fixture.adapter.active_session_count(), 0);
    assert_eq!(fixture.adapter.active_setup_resource_count(None), 0);

    let events = fixture.adapter.recorded_events();
    let mut teardown_counts: HashMap<Option<&str>, usize> = HashMap::new();
    for event in events.iter().filter(|event| event.stage == FakeSessionStage::Shutdown) {
        *teardown_counts.entry(event.session_id.as_deref()).or_default() += 1;
    }
    assert!(teardown_counts.values().all(|count| *count == 1));
    assert_eq!(events.iter().filter(|event| event.stage == FakeSessionStage::AdapterShutdown).count(), 1);
}

#[tokio::test]
async fn the_daemons_shutdown_lets_each_ready_connection_put_things_back_first_an_idle_retirement_does_not() {
    let fixture = Fixture::with_idle_retention(&["prepare-idle", "prepare-shutdown"], 10);
    let idle = fixture.runtime.open_session(&fixture.devices[0].device_id, &owner("idle")).await.unwrap();
    idle.close();
    fixture.clock.advance_by(10);
    let teardown = fixture.adapter.barrier(FakeSessionStage::Shutdown);
    fixture.runtime.retire_idle_sessions();
    teardown.wait_for_arrivals(1).await;
    let after_retire = fixture.adapter.recorded_events();
    assert!(after_retire.iter().any(|event| event.stage == FakeSessionStage::Shutdown));
    assert!(!after_retire.iter().any(|event| event.stage == FakeSessionStage::PrepareShutdown));

    let live = fixture.runtime.open_session(&fixture.devices[1].device_id, &owner("live")).await.unwrap();
    live.close();
    fixture.runtime.shutdown().await;
    let stages: Vec<FakeSessionStage> = fixture
        .adapter
        .recorded_events()
        .into_iter()
        .filter(|event| event.session_id.as_deref() == Some(live.access().session_id()))
        .map(|event| event.stage)
        .collect();
    let prepared = stages.iter().position(|stage| *stage == FakeSessionStage::PrepareShutdown).unwrap();
    let torn_down = stages.iter().position(|stage| *stage == FakeSessionStage::Shutdown).unwrap();
    assert!(prepared < torn_down);
}

fn invalidation_reason() -> TrailError {
    TrailError::new(TrailErrorCode::DeviceChanged, "The deterministic test invalidated the Session.")
}

async fn open_failure(
    runtime: &RuntimeCoordinator,
    device_id: &DeviceId,
    owner: &SessionOwnerRequest,
) -> Option<TrailErrorCode> {
    match runtime.open_session(device_id, owner).await {
        Ok(unexpected) => {
            unexpected.close();
            panic!("The injected setup stage should fail.");
        }
        Err(error) => Some(error.code),
    }
}

fn spawn_open(
    runtime: &Arc<RuntimeCoordinator>,
    device_id: &DeviceId,
    suffix: &'static str,
) -> JoinHandle<TrailResult<SessionHandle>> {
    let (runtime, device_id) = (runtime.clone(), device_id.clone());
    tokio::spawn(async move { runtime.open_session(&device_id, &owner(suffix)).await })
}

fn teardowns_of(adapter: &FakeSessionAdapter, session_id: &str) -> usize {
    adapter
        .recorded_events()
        .iter()
        .filter(|event| event.stage == FakeSessionStage::Shutdown && event.session_id.as_deref() == Some(session_id))
        .count()
}

fn normalized_journal(entries: &[FakeSessionSetupJournalEntry]) -> Vec<String> {
    entries
        .iter()
        .map(|entry| {
            let action = match entry.action {
                FakeSessionSetupJournalAction::Started => "started",
                FakeSessionSetupJournalAction::RolledBack => "rolledBack",
            };
            format!("{action}:{}", resource_name(entry.resource))
        })
        .collect()
}

fn resource_name(resource: FakeSessionSetupResource) -> &'static str {
    match resource {
        FakeSessionSetupResource::ArtifactReservation => "artifactReservation",
        FakeSessionSetupResource::RunnerProcess => "runnerProcess",
        FakeSessionSetupResource::PrivateTransport => "privateTransport",
    }
}

fn owner(suffix: &str) -> SessionOwnerRequest {
    suffixed_owner("lifecycle", "lifecycle.test", suffix)
}

struct Fixture {
    devices: Vec<DeviceDescriptor>,
    adapter: Arc<FakeSessionAdapter>,
    clock: Arc<FakeRuntimeClock>,
    runtime: Arc<RuntimeCoordinator>,
}

impl Fixture {
    fn make(native_ids: &[&str]) -> Self {
        Self::with_idle_retention(native_ids, RuntimePolicy::DEFAULT.idle_retention_nanoseconds)
    }

    fn with_idle_retention(native_ids: &[&str], idle_retention_nanoseconds: u64) -> Self {
        let devices: Vec<DeviceDescriptor> = native_ids
            .iter()
            .map(|native| named_device(DeviceNamespace::IosSimulator, native, &format!("Device {native}"), "Fake"))
            .collect();
        let adapter = Arc::new(FakeSessionAdapter::new(devices.clone()));
        let clock = Arc::new(FakeRuntimeClock::new(0));
        let mut configuration = RuntimeCoordinatorConfiguration::new("daemon-lifecycle", vec![adapter.clone()]);
        configuration.policy = RuntimePolicy { idle_retention_nanoseconds, ..RuntimePolicy::DEFAULT };
        configuration.clock = clock.clone() as SharedClock;
        configuration.id_generator = Arc::new(FakeIdGenerator::new());
        let runtime = RuntimeCoordinator::new(configuration).unwrap();
        Self { devices, adapter, clock, runtime }
    }
}

#[derive(Clone, Copy)]
enum SetupFailurePoint {
    Resolve,
    CreateBoundary,
    Resource(FakeSessionSetupResource),
    ReadinessPing,
}

struct SetupFailureCase {
    point: SetupFailurePoint,
    expected_code: TrailErrorCode,
    expected_journal: &'static [&'static str],
}

impl SetupFailureCase {
    fn name(&self) -> &'static str {
        match self.point {
            SetupFailurePoint::Resolve => "resolve",
            SetupFailurePoint::CreateBoundary => "create-boundary",
            SetupFailurePoint::Resource(resource) => resource_name(resource),
            SetupFailurePoint::ReadinessPing => "readiness-ping",
        }
    }

    fn inject(&self, adapter: &FakeSessionAdapter) {
        let fault = FakeStageFault::new(TrailError::new(self.expected_code, "Injected setup failure."));
        self.set(adapter, Some(fault));
    }

    fn clear(&self, adapter: &FakeSessionAdapter) {
        self.set(adapter, None);
    }

    fn set(&self, adapter: &FakeSessionAdapter, fault: Option<FakeStageFault>) {
        match self.point {
            SetupFailurePoint::Resolve => adapter.set_fault(fault, FakeSessionStage::Resolve),
            SetupFailurePoint::CreateBoundary => adapter.set_fault(fault, FakeSessionStage::Create),
            SetupFailurePoint::Resource(resource) => adapter.set_setup_fault(fault, resource),
            SetupFailurePoint::ReadinessPing => adapter.set_fault(fault, FakeSessionStage::Ping),
        }
    }
}

fn setup_failure_cases() -> [SetupFailureCase; 6] {
    use FakeSessionSetupResource::{ArtifactReservation, PrivateTransport, RunnerProcess};
    use SetupFailurePoint::{CreateBoundary, ReadinessPing, Resolve, Resource};

    const EVERY_RESOURCE: &[&str] = &[
        "started:artifactReservation",
        "started:runnerProcess",
        "started:privateTransport",
        "rolledBack:privateTransport",
        "rolledBack:runnerProcess",
        "rolledBack:artifactReservation",
    ];
    let case = |point, expected_code, expected_journal| SetupFailureCase { point, expected_code, expected_journal };
    [
        case(Resolve, TrailErrorCode::DeviceNotReady, &[]),
        case(CreateBoundary, TrailErrorCode::RunnerBuildFailed, &[]),
        case(
            Resource(ArtifactReservation),
            TrailErrorCode::RunnerBuildFailed,
            &["started:artifactReservation", "rolledBack:artifactReservation"],
        ),
        case(
            Resource(RunnerProcess),
            TrailErrorCode::RunnerUnavailable,
            &[
                "started:artifactReservation",
                "started:runnerProcess",
                "rolledBack:runnerProcess",
                "rolledBack:artifactReservation",
            ],
        ),
        case(Resource(PrivateTransport), TrailErrorCode::RunnerUnavailable, EVERY_RESOURCE),
        case(ReadinessPing, TrailErrorCode::RunnerUnavailable, EVERY_RESOURCE),
    ]
}
