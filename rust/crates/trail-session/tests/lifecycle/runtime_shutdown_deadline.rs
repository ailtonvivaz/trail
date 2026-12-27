use std::sync::Arc;

use trail_base::{DeviceNamespace, SharedClock, TrailError, TrailErrorCode};
use trail_device::DeviceDescriptor;
use trail_runtime::{CleanupFailure, SessionLifecycleState, SessionOwnerRequest};
use trail_session::testing::{FakeIdGenerator, FakeRuntimeClock, FakeSessionAdapter, FakeSessionStage};
use trail_session::{RuntimeCoordinator, RuntimeCoordinatorConfiguration, RuntimePolicy};

use crate::lifecycle::helpers::{named_device, suffixed_owner};

#[tokio::test]
async fn shutdown_bounds_owner_drain_and_a_connection_that_ignores_cancellation() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let device = device("owner-timeout");
    let adapter = Arc::new(FakeSessionAdapter::new(vec![device.clone()]));
    let connection_shutdown = adapter.barrier(FakeSessionStage::Shutdown);
    connection_shutdown.close();
    let runtime = runtime(
        adapter,
        clock.clone(),
        RuntimePolicy {
            retirement_deadline_nanoseconds: 20,
            shutdown_owner_drain_nanoseconds: 10,
            shutdown_slot_teardown_nanoseconds: 50,
            ..RuntimePolicy::DEFAULT
        },
    );
    let handle = runtime.open_session(&device.device_id, &owner("held")).await.unwrap();

    let shutdown = {
        let runtime = runtime.clone();
        tokio::spawn(async move { runtime.shutdown().await })
    };
    clock.wait_for_pending_sleeps(1).await;
    clock.advance_by(10);

    connection_shutdown.wait_for_arrivals(1).await;
    clock.wait_for_pending_sleeps(1).await;
    clock.advance_by(20);

    let report = shutdown.await.unwrap();
    let messages: Vec<&str> = report.cleanup_failures.iter().map(|failure| failure.message.as_str()).collect();
    assert_eq!(
        messages,
        ["Session owners did not drain before shutdown.", "Session teardown exceeded its retirement deadline."]
    );
    assert!(report.cleanup_failures.iter().all(|failure| failure.code == TrailErrorCode::Timeout));

    handle.close();
    connection_shutdown.open();
}

#[tokio::test]
async fn shutdown_bounds_quarantine_recovery_at_the_slot_teardown_deadline() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let device = device("slot-timeout");
    let adapter = Arc::new(FakeSessionAdapter::new(vec![device.clone()]));
    adapter.set_teardown_absence_proven(false);
    let connection_shutdown = adapter.barrier(FakeSessionStage::Shutdown);
    connection_shutdown.close();
    let runtime = runtime(
        adapter.clone(),
        clock.clone(),
        RuntimePolicy {
            retirement_deadline_nanoseconds: 100,
            shutdown_owner_drain_nanoseconds: 10,
            shutdown_slot_teardown_nanoseconds: 30,
            ..RuntimePolicy::DEFAULT
        },
    );
    let handle = runtime.open_session(&device.device_id, &owner("released")).await.unwrap();
    handle.close();

    runtime.invalidate_session(&device.device_id, TrailError::new(TrailErrorCode::RunnerUnavailable, "injected"));
    connection_shutdown.wait_for_arrivals(1).await;
    connection_shutdown.open();
    wait_for_state(SessionLifecycleState::Quarantined, &runtime).await;

    let recovery = adapter.barrier(FakeSessionStage::Recover);
    recovery.close();
    let shutdown = {
        let runtime = runtime.clone();
        tokio::spawn(async move { runtime.shutdown().await })
    };
    recovery.wait_for_arrivals(1).await;
    clock.wait_for_pending_sleeps(1).await;
    clock.advance_by(30);

    let report = shutdown.await.unwrap();
    assert_eq!(
        report.cleanup_failures,
        [CleanupFailure::new(
            device.device_id.as_str(),
            TrailErrorCode::Timeout,
            "Session slot teardown exceeded its shutdown deadline.",
        )]
    );
    recovery.open();
}

#[tokio::test]
async fn shutdown_bounds_an_adapter_that_ignores_cancellation() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let adapter = Arc::new(FakeSessionAdapter::new(Vec::new()));
    let adapter_shutdown = adapter.barrier(FakeSessionStage::AdapterShutdown);
    adapter_shutdown.close();
    let runtime = runtime(
        adapter,
        clock.clone(),
        RuntimePolicy { shutdown_slot_teardown_nanoseconds: 40, ..RuntimePolicy::DEFAULT },
    );

    let shutdown = {
        let runtime = runtime.clone();
        tokio::spawn(async move { runtime.shutdown().await })
    };
    adapter_shutdown.wait_for_arrivals(1).await;
    clock.wait_for_pending_sleeps(1).await;
    clock.advance_by(40);

    let report = shutdown.await.unwrap();
    assert_eq!(
        report.cleanup_failures,
        [CleanupFailure::new(
            "adapter:ios-simulator",
            TrailErrorCode::Timeout,
            "Adapter shutdown exceeded its deadline.",
        )]
    );
    adapter_shutdown.open();
}

async fn wait_for_state(expected: SessionLifecycleState, runtime: &RuntimeCoordinator) {
    for _ in 0..100 {
        if runtime.session_snapshots().first().map(|snapshot| snapshot.state) == Some(expected) {
            return;
        }
        tokio::task::yield_now().await;
    }
    panic!("Session did not reach {expected:?}.");
}

fn runtime(
    adapter: Arc<FakeSessionAdapter>,
    clock: Arc<FakeRuntimeClock>,
    policy: RuntimePolicy,
) -> Arc<RuntimeCoordinator> {
    let mut configuration = RuntimeCoordinatorConfiguration::new("daemon", vec![adapter]);
    configuration.policy = policy;
    configuration.clock = clock as SharedClock;
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    RuntimeCoordinator::new(configuration).unwrap()
}

fn owner(suffix: &str) -> SessionOwnerRequest {
    suffixed_owner("test", "shutdown.test", suffix)
}

fn device(native: &str) -> DeviceDescriptor {
    named_device(DeviceNamespace::IosSimulator, native, native, "iOS")
}
