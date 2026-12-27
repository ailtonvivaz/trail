use std::sync::{Arc, Mutex};

use tokio::task::JoinSet;
use trail_base::{EventStream, TrailError, TrailErrorCode, TrailResult, event_stream};
use trail_device::{DeviceDescriptor, DeviceObservedState};
use trail_runtime::{
    SessionCallConfirmation, SessionClaimKind, SessionClientKind, SessionOperationKind, SessionOwnerRequest,
};

use crate::session::support::{device_id, owner, runtime_with, started_device};
use trail_session::testing::{FakeSessionAdapter, FakeSessionStage, FakeStageBarrier, FakeStageFault};
use trail_session::{RuntimeCoordinator, RuntimePolicy, SessionHandle};

fn indexed_owner(index: usize) -> SessionOwnerRequest {
    owner(SessionClientKind::Test, &format!("test-{index}"), "test.operation", &format!("correlation-{index}"))
}

fn device(native: &str) -> DeviceDescriptor {
    let id = device_id(native);
    started_device(&id, &format!("boot-{native}"))
}

struct Fixture {
    device: DeviceDescriptor,
    adapter: Arc<FakeSessionAdapter>,
    runtime: Arc<RuntimeCoordinator>,
}

fn fixture() -> Fixture {
    let device = device("device");
    let adapter = Arc::new(FakeSessionAdapter::new(vec![device.clone()]));
    let runtime = runtime_with(vec![adapter.clone()], 0).unwrap().runtime;
    Fixture { device, adapter, runtime }
}

fn close_all(handles: &[SessionHandle]) {
    for handle in handles {
        handle.close();
    }
}

#[derive(Clone, Default)]
struct OrderLedger(Arc<Mutex<Vec<String>>>);

impl OrderLedger {
    fn append(&self, value: impl Into<String>) {
        self.0.lock().unwrap().push(value.into());
    }

    fn values(&self) -> Vec<String> {
        self.0.lock().unwrap().clone()
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn one_hundred_concurrent_acquires_share_one_creation_and_own_distinct_leases() {
    let fixture = fixture();
    let mut opens = JoinSet::new();
    for index in 0..100 {
        let runtime = fixture.runtime.clone();
        let device_id = fixture.device.device_id.clone();
        opens.spawn(async move { runtime.open_session(&device_id, &indexed_owner(index)).await });
    }
    let mut handles = Vec::new();
    while let Some(opened) = opens.join_next().await {
        handles.push(opened.unwrap().unwrap());
    }

    let snapshots = fixture.runtime.session_snapshots();
    let snapshot = snapshots.first().unwrap();
    assert_eq!(handles.len(), 100);
    assert_eq!(snapshot.refcount, 100);
    assert_eq!(snapshot.owners.len(), 100);
    assert_eq!(fixture.adapter.create_count(), 1);

    close_all(&handles);
    let after_close = fixture.runtime.session_snapshots().into_iter().next().unwrap();
    assert_eq!(after_close.refcount, 0);
    assert!(after_close.owners.is_empty());
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn different_devices_create_in_parallel_while_the_same_device_remains_single_flight() {
    let first = device("A");
    let second = device("B");
    let adapter = Arc::new(FakeSessionAdapter::new(vec![first.clone(), second.clone()]));
    let create_barrier = adapter.barrier(FakeSessionStage::Create);
    create_barrier.close();
    let runtime = runtime_with(vec![adapter.clone()], 0).unwrap().runtime;

    let first_open = {
        let runtime = runtime.clone();
        tokio::spawn(async move { runtime.open_session(&first.device_id, &indexed_owner(1)).await })
    };
    let second_open = {
        let runtime = runtime.clone();
        tokio::spawn(async move { runtime.open_session(&second.device_id, &indexed_owner(2)).await })
    };
    create_barrier.wait_for_arrivals(2).await;
    assert_eq!(create_barrier.arrivals(), 2);
    create_barrier.open();

    let handles = [first_open.await.unwrap().unwrap(), second_open.await.unwrap().unwrap()];
    close_all(&handles);
    runtime.shutdown().await;
}

#[tokio::test]
async fn scoped_operations_release_once_on_success_and_failure() {
    let fixture = fixture();
    let value = fixture
        .runtime
        .with_session(&fixture.device.device_id, &indexed_owner(1), SessionOperationKind::Change, |access| async move {
            access.ping().await?;
            Ok(42)
        })
        .await
        .unwrap();
    assert_eq!(value, 42);
    assert_eq!(fixture.runtime.session_snapshots().first().map(|snapshot| snapshot.refcount), Some(0));

    let failed: TrailResult<i32> = fixture
        .runtime
        .with_session(&fixture.device.device_id, &indexed_owner(2), SessionOperationKind::Change, |_| async {
            Err(TrailError::new(TrailErrorCode::Internal, "expected"))
        })
        .await;
    assert_eq!(failed.unwrap_err().code, TrailErrorCode::Internal);
    assert_eq!(fixture.runtime.session_snapshots().first().map(|snapshot| snapshot.refcount), Some(0));
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_ready_session_reacquires_through_its_connection_without_platform_rediscovery() {
    let fixture = fixture();
    let first = fixture.runtime.open_session(&fixture.device.device_id, &indexed_owner(1)).await.unwrap();
    first.close();
    fixture.adapter.set_fault(
        Some(FakeStageFault::new(TrailError::new(TrailErrorCode::DeviceNotReady, "rediscovery must not run"))),
        FakeSessionStage::Resolve,
    );

    let second = fixture.runtime.open_session(&fixture.device.device_id, &indexed_owner(2)).await.unwrap();
    assert_eq!(second.access().session_id(), first.access().session_id());
    assert_eq!(second.access().generation(), first.access().generation());
    assert_eq!(fixture.adapter.create_count(), 1);
    second.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_failed_ready_connection_fence_retires_the_generation_before_reacquire() {
    let fixture = fixture();
    let first = fixture.runtime.open_session(&fixture.device.device_id, &indexed_owner(1)).await.unwrap();
    first.close();
    // A fence failure that another generation cannot fix retires the generation and fails the
    // acquire at once (a Runner loss reopens inside the same open).
    fixture.adapter.set_fault(
        Some(FakeStageFault::new(TrailError::new(TrailErrorCode::DeviceNotReady, "device not ready"))),
        FakeSessionStage::Ping,
    );

    let error = fixture.runtime.open_session(&fixture.device.device_id, &indexed_owner(2)).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DeviceNotReady);

    fixture.adapter.set_fault(None, FakeSessionStage::Ping);
    let replacement = fixture.runtime.open_session(&fixture.device.device_id, &indexed_owner(3)).await.unwrap();
    assert_eq!(replacement.access().generation(), first.access().generation() + 1);
    assert_eq!(fixture.adapter.create_count(), 2);
    replacement.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn runner_maintenance_claim_conflicts_immediately_and_names_its_holder() {
    let fixture = fixture();
    let first = Arc::new(fixture.runtime.open_session(&fixture.device.device_id, &indexed_owner(1)).await.unwrap());
    let second = fixture.runtime.open_session(&fixture.device.device_id, &indexed_owner(2)).await.unwrap();
    let hold = Arc::new(FakeStageBarrier::new(false));
    let first_claim = {
        let (first, hold) = (first.clone(), hold.clone());
        tokio::spawn(async move {
            first
                .with_claim(SessionClaimKind::RunnerMaintenance, |_| async move {
                    hold.arrive_and_wait().await;
                    Ok(())
                })
                .await
        })
    };
    hold.wait_for_arrivals(1).await;

    let error = second.with_claim(SessionClaimKind::RunnerMaintenance, |_| async { Ok(()) }).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ClaimConflict);
    assert_eq!(error.details.first().map(|detail| detail.key.as_str()), Some("holderOwnerId"));

    hold.open();
    first_claim.await.unwrap().unwrap();
    first.close();
    second.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn while_a_scenario_runs_only_its_own_session_changes_the_device_and_reading_still_works() {
    let fixture = fixture();
    let run = Arc::new(fixture.runtime.open_session(&fixture.device.device_id, &indexed_owner(1)).await.unwrap());
    let other = fixture.runtime.open_session(&fixture.device.device_id, &indexed_owner(2)).await.unwrap();
    let hold = Arc::new(FakeStageBarrier::new(false));
    let claim = {
        let (run, hold) = (run.clone(), hold.clone());
        tokio::spawn(async move {
            run.with_claim(SessionClaimKind::ScenarioRun, |_| async move {
                hold.arrive_and_wait().await;
                Ok(())
            })
            .await
        })
    };
    hold.wait_for_arrivals(1).await;

    let error = other.access().perform_ordered_mutation("other", true, || async { Ok(()) }).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ClaimConflict);
    assert_eq!(error.detail_value("holder"), Some("scenarioRun"));
    run.access().perform_ordered_mutation("step", true, || async { Ok(()) }).await.unwrap();
    other.access().perform_ordered_mutation("read", false, || async { Ok(()) }).await.unwrap();

    hold.open();
    claim.await.unwrap().unwrap();
    other.access().perform_ordered_mutation("after", true, || async { Ok(()) }).await.unwrap();
    run.close();
    other.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn mutations_execute_in_explicit_admission_order() {
    let fixture = fixture();
    let handle = fixture.runtime.open_session(&fixture.device.device_id, &indexed_owner(1)).await.unwrap();
    let first_gate = Arc::new(FakeStageBarrier::new(false));
    let ledger = OrderLedger::default();

    let first = {
        let (access, gate, ledger) = (handle.access().clone(), first_gate.clone(), ledger.clone());
        tokio::spawn(async move {
            access
                .perform_ordered_mutation("first", true, move || async move {
                    ledger.append("first-start");
                    gate.arrive_and_wait().await;
                    ledger.append("first-end");
                    Ok(())
                })
                .await
        })
    };
    first_gate.wait_for_arrivals(1).await;
    let second = {
        let (access, ledger) = (handle.access().clone(), ledger.clone());
        tokio::spawn(async move {
            access
                .perform_ordered_mutation("second", true, move || async move {
                    ledger.append("second");
                    Ok(())
                })
                .await
        })
    };
    first_gate.open();

    let first_receipt = first.await.unwrap().unwrap();
    let second_receipt = second.await.unwrap().unwrap();
    assert!(first_receipt.sequence < second_receipt.sequence);
    assert_eq!(ledger.values(), ["first-start", "first-end", "second"]);
    handle.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_queued_mutation_keeps_the_confirmation_of_the_call_that_enqueued_it() {
    let fixture = fixture();
    let handle = fixture.runtime.open_session(&fixture.device.device_id, &indexed_owner(1)).await.unwrap();
    let first_gate = Arc::new(FakeStageBarrier::new(false));
    let ledger = OrderLedger::default();

    let first = {
        let (access, gate, ledger) = (handle.access().clone(), first_gate.clone(), ledger.clone());
        tokio::spawn(SessionCallConfirmation::scope(true, async move {
            access
                .perform_ordered_mutation("first", true, move || async move {
                    ledger.append(format!("first-confirmed={}", SessionCallConfirmation::is_confirmed()));
                    gate.arrive_and_wait().await;
                    Ok(())
                })
                .await
        }))
    };
    first_gate.wait_for_arrivals(1).await;
    // Enqueued behind the confirmed one, by a call that did not confirm. It starts from the
    // confirmed mutation's completion, which must not leak its confirmation.
    let second = {
        let (access, ledger) = (handle.access().clone(), ledger.clone());
        tokio::spawn(async move {
            access
                .perform_ordered_mutation("second", true, move || async move {
                    ledger.append(format!("second-confirmed={}", SessionCallConfirmation::is_confirmed()));
                    Ok(())
                })
                .await
        })
    };
    first_gate.open();

    first.await.unwrap().unwrap();
    second.await.unwrap().unwrap();
    assert_eq!(ledger.values(), ["first-confirmed=true", "second-confirmed=false"]);
    handle.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn invalidation_fences_an_old_lease_and_never_changes_the_next_generation_refcount() {
    let fixture = fixture();
    let old = fixture.runtime.open_session(&fixture.device.device_id, &indexed_owner(1)).await.unwrap();
    fixture
        .runtime
        .invalidate_session(&fixture.device.device_id, TrailError::new(TrailErrorCode::DeviceChanged, "new boot"));
    let replacement = fixture.runtime.open_session(&fixture.device.device_id, &indexed_owner(2)).await.unwrap();
    assert!(replacement.access().generation() > old.access().generation());

    let error = old.access().ping().await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::SessionStale);
    old.close();
    let snapshot = fixture.runtime.session_snapshots().into_iter().next().unwrap();
    assert_eq!(snapshot.refcount, 1);
    assert_eq!(snapshot.stale_release_count, 1);
    replacement.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_device_stopped_outside_trail_loses_its_session_and_a_running_or_unreadable_one_keeps_it() {
    let fixture = fixture();
    let device_id = fixture.device.device_id.clone();
    let handle = fixture.runtime.open_session(&device_id, &indexed_owner(1)).await.unwrap();

    // No cheap read, then a running device: the Session stays.
    assert!(fixture.runtime.retire_sessions_of_stopped_devices().await.is_empty());
    fixture.adapter.set_live_power_state(Some(DeviceObservedState::Started), &device_id);
    assert!(fixture.runtime.retire_sessions_of_stopped_devices().await.is_empty());
    handle.access().ping().await.unwrap();

    // Shutting down (Device Hub closed, `simctl shutdown`): retired at once, Runner included.
    fixture.adapter.set_live_power_state(Some(DeviceObservedState::Transitioning), &device_id);
    assert_eq!(fixture.runtime.retire_sessions_of_stopped_devices().await, std::slice::from_ref(&device_id));
    let error = handle.access().ping().await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::SessionStale);
    handle.close();

    // Retirement tears the connection down in the background.
    let mut remaining = fixture.adapter.active_session_count();
    for _ in 0..1_000 {
        if remaining == 0 {
            break;
        }
        tokio::task::yield_now().await;
        remaining = fixture.adapter.active_session_count();
    }
    assert_eq!(remaining, 0);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn the_power_watch_retires_a_stopped_device_on_a_change_signal_not_on_an_interval() {
    let device = device("device");
    let adapter = Arc::new(FakeSessionAdapter::new(vec![device.clone()]));
    let clock = Arc::new(trail_session::testing::FakeRuntimeClock::new(0));
    let mut configuration = trail_session::RuntimeCoordinatorConfiguration::new("daemon", vec![adapter.clone()]);
    configuration.policy =
        RuntimePolicy { device_power_watch_interval_nanoseconds: 3_600_000_000_000, ..RuntimePolicy::DEFAULT };
    configuration.clock = clock;
    configuration.id_generator = Arc::new(trail_session::testing::FakeIdGenerator::new());
    let runtime = RuntimeCoordinator::new(configuration).unwrap();
    let (signal, changes): (_, EventStream<()>) = event_stream(trail_base::Buffering::Unbounded);
    runtime.start_power_watch(changes);
    let handle = runtime.open_session(&device.device_id, &indexed_owner(1)).await.unwrap();

    adapter.set_live_power_state(Some(DeviceObservedState::Transitioning), &device.device_id);
    signal.send(());
    let mut fenced = false;
    for _ in 0..1_000_000 {
        match handle.access().ping().await {
            Ok(_) => tokio::task::yield_now().await,
            Err(error) => {
                fenced = error.code == TrailErrorCode::SessionStale;
                break;
            }
        }
    }
    assert!(fenced);
    handle.close();
    signal.finish();
    runtime.shutdown().await;
}

#[tokio::test]
async fn a_stale_lease_cannot_invalidate_its_replacement_generation() {
    let fixture = fixture();
    let old = fixture.runtime.open_session(&fixture.device.device_id, &indexed_owner(1)).await.unwrap();
    fixture.runtime.invalidate_session(
        &fixture.device.device_id,
        TrailError::new(TrailErrorCode::DeviceChanged, "replace old generation"),
    );
    let replacement = fixture.runtime.open_session(&fixture.device.device_id, &indexed_owner(2)).await.unwrap();

    old.access().invalidate_session(TrailError::new(TrailErrorCode::DeviceChanged, "stale access must be ignored"));

    let receipt = replacement.access().ping().await.unwrap();
    assert_eq!(receipt.generation, replacement.access().generation());
    let snapshot = fixture.runtime.session_snapshots().into_iter().next().unwrap();
    assert_eq!(snapshot.generation, replacement.access().generation());
    assert_eq!(snapshot.refcount, 1);
    old.close();
    replacement.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn deferred_invalidation_retires_the_generation_after_its_lease_closes() {
    let fixture = fixture();
    let handle = fixture.runtime.open_session(&fixture.device.device_id, &indexed_owner(1)).await.unwrap();
    let generation = handle.access().generation();
    let invalidation_installed = Arc::new(FakeStageBarrier::new(false));
    let mutation = {
        let (access, installed) = (handle.access().clone(), invalidation_installed.clone());
        tokio::spawn(async move {
            let inner = access.clone();
            access
                .perform_ordered_mutation("boot-fence", true, move || async move {
                    inner.invalidate_session(TrailError::new(TrailErrorCode::DeviceChanged, "boot changed"));
                    installed.arrive_and_wait().await;
                    Ok(())
                })
                .await
        })
    };
    invalidation_installed.wait_for_arrivals(1).await;

    handle.close();
    invalidation_installed.open();

    let error = mutation.await.unwrap().unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DeviceChanged);
    let replacement = fixture.runtime.open_session(&fixture.device.device_id, &indexed_owner(2)).await.unwrap();
    assert_eq!(replacement.access().generation(), generation + 1);
    replacement.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn uncertain_teardown_quarantines_before_recovery_allows_a_new_generation() {
    let fixture = fixture();
    let first = fixture.runtime.open_session(&fixture.device.device_id, &indexed_owner(1)).await.unwrap();
    fixture.adapter.set_teardown_absence_proven(false);
    fixture
        .runtime
        .invalidate_session(&fixture.device.device_id, TrailError::new(TrailErrorCode::RunnerUnavailable, "uncertain"));
    fixture.adapter.set_recovery_absence_proven(true);

    let second = fixture.runtime.open_session(&fixture.device.device_id, &indexed_owner(2)).await.unwrap();
    assert!(second.access().generation() > first.access().generation());
    assert!(fixture.adapter.recorded_events().iter().any(|event| event.stage == FakeSessionStage::Recover));
    first.close();
    second.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_clean_setup_failure_is_not_cached_and_a_later_acquire_succeeds() {
    let fixture = fixture();
    fixture.adapter.set_fault(
        Some(FakeStageFault::new(TrailError::new(TrailErrorCode::RunnerBuildFailed, "injected"))),
        FakeSessionStage::Create,
    );
    let error = fixture.runtime.open_session(&fixture.device.device_id, &indexed_owner(1)).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::RunnerBuildFailed);

    fixture.adapter.set_fault(None, FakeSessionStage::Create);
    let handle = fixture.runtime.open_session(&fixture.device.device_id, &indexed_owner(2)).await.unwrap();
    assert_eq!(handle.access().generation(), 2);
    handle.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn cancelling_the_only_creation_waiter_cleans_any_late_resource() {
    let fixture = fixture();
    let create_barrier = fixture.adapter.barrier(FakeSessionStage::Create);
    create_barrier.close();
    let shutdown_barrier = fixture.adapter.barrier(FakeSessionStage::Shutdown);
    let shutdown_complete_barrier = fixture.adapter.barrier(FakeSessionStage::ShutdownComplete);
    let open = {
        let (runtime, device_id) = (fixture.runtime.clone(), fixture.device.device_id.clone());
        tokio::spawn(async move { runtime.open_session(&device_id, &indexed_owner(1)).await })
    };
    create_barrier.wait_for_arrivals(1).await;
    open.abort();
    create_barrier.open();
    match open.await {
        Ok(Ok(leaked)) => {
            leaked.close();
            panic!("The cancelled waiter should not receive a handle");
        }
        Ok(Err(error)) => assert_eq!(error.code, TrailErrorCode::Cancelled),
        Err(join) => assert!(join.is_cancelled()),
    }
    shutdown_barrier.wait_for_arrivals(1).await;
    shutdown_complete_barrier.wait_for_arrivals(1).await;
    assert_eq!(fixture.adapter.active_session_count(), 0);
    fixture.runtime.shutdown().await;
}
