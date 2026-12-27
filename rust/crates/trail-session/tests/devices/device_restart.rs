//! Restarting a device: the Session is fenced first, or rides through a reboot inside itself.

use std::sync::{Arc, Mutex};

use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceLifecycleCoordinator, DeviceObservedState, DeviceRestartResult,
    DeviceStopResult,
};
use trail_runtime::{SessionClientKind, SessionOwnerRequest, SessionReadiness};
use trail_session::RuntimeCoordinator;
use trail_session::testing::{FakeSessionAdapter, FakeSessionStage, FakeStageBarrier, FakeStageFault};

use crate::devices::support::{owner, runtime_with};

fn started_device(native: &str) -> DeviceDescriptor {
    let id = DeviceId::new(DeviceNamespace::IosSimulator, native).unwrap();
    let mut init = DeviceDescriptorInit::new(id, native, "iOS Test", DeviceObservedState::Started, 1);
    init.boot_identity = Some(format!("boot-{native}"));
    init.session_readiness = SessionReadiness::Ready;
    DeviceDescriptor::new(init).unwrap()
}

fn restart_owner(operation: &str) -> SessionOwnerRequest {
    owner(SessionClientKind::Test, "device-restart-tests", operation, &format!("corr-{operation}"))
}

fn runtime_over(adapter: &Arc<FakeSessionAdapter>) -> Arc<RuntimeCoordinator> {
    runtime_with(vec![adapter.clone()], 0).unwrap().runtime
}

fn stages(adapter: &FakeSessionAdapter) -> Vec<FakeSessionStage> {
    adapter.recorded_events().iter().map(|event| event.stage).collect()
}

fn power_stages(adapter: &FakeSessionAdapter) -> Vec<FakeSessionStage> {
    let mut stages = stages(adapter);
    stages.retain(|stage| matches!(stage, FakeSessionStage::Stop | FakeSessionStage::Start));
    stages
}

#[tokio::test]
async fn restart_fences_admission_and_tears_down_the_session_before_the_provider() {
    let device = started_device("fenced-restart");
    let device_id = device.device_id.clone();
    let adapter = Arc::new(FakeSessionAdapter::new(vec![device]));
    let runtime = runtime_over(&adapter);
    let handle = runtime.open_session(&device_id, &restart_owner("hold")).await.unwrap();

    let restart = {
        let (runtime, device_id) = (runtime.clone(), device_id.clone());
        tokio::spawn(async move { runtime.restart_device(&device_id).await })
    };
    let mut observed_fence = false;
    for _ in 0..100 {
        if observed_fence {
            break;
        }
        match runtime.open_session(&device_id, &restart_owner("late")).await {
            Ok(late) => {
                late.close();
                tokio::task::yield_now().await;
            }
            Err(error) => observed_fence = error.code == TrailErrorCode::DeviceNotReady,
        }
    }
    assert!(observed_fence);

    handle.close();
    let result = restart.await.unwrap().unwrap();
    assert!(!result.was_stopped);
    assert_eq!(result.device.observed_state, DeviceObservedState::Started);
    assert!(adapter.resource_ledger().is_empty());

    let events = adapter.recorded_events();
    let sequence = |stage| events.iter().find(|event| event.stage == stage).unwrap().sequence;
    assert!(sequence(FakeSessionStage::ShutdownComplete) < sequence(FakeSessionStage::Stop));
    assert!(sequence(FakeSessionStage::Stop) < sequence(FakeSessionStage::Start));
    assert!(runtime.session_snapshots().is_empty());
}

#[tokio::test]
async fn a_session_that_restarts_inside_itself_keeps_its_generation_and_leases_through_the_reboot() {
    let device = started_device("warm-restart");
    let device_id = device.device_id.clone();
    let adapter = Arc::new(FakeSessionAdapter::new(vec![device]));
    adapter.set_restarts_in_session(true);
    let runtime = runtime_over(&adapter);
    let handle = runtime.open_session(&device_id, &restart_owner("stream-hold")).await.unwrap();

    let before = runtime.session_snapshots().into_iter().next().unwrap();
    assert!(runtime.restart_keeps_session(&device_id));

    let result = runtime.restart_device(&device_id).await.unwrap();

    assert!(!result.was_stopped);
    assert_eq!(result.device.boot_identity.as_deref(), Some("rebooted-1-warm-restart"));
    assert_eq!(adapter.in_session_restarts(), std::slice::from_ref(&before.session_id));
    let after = runtime.session_snapshots().into_iter().next().unwrap();
    assert_eq!(after.session_id, before.session_id);
    assert_eq!(after.generation, before.generation);
    assert_eq!(after.refcount, before.refcount);
    let stages = stages(&adapter);
    assert!(
        !stages.contains(&FakeSessionStage::Stop)
            && !stages.contains(&FakeSessionStage::Start)
            && !stages.contains(&FakeSessionStage::ShutdownComplete)
    );
    handle.access().ping().await.unwrap();
    handle.close();
}

#[tokio::test]
async fn without_a_ready_session_the_restart_is_cold_even_on_a_platform_that_restarts_in_place() {
    let device = started_device("cold-restart");
    let device_id = device.device_id.clone();
    let adapter = Arc::new(FakeSessionAdapter::new(vec![device]));
    adapter.set_restarts_in_session(true);
    let runtime = runtime_over(&adapter);
    assert!(!runtime.restart_keeps_session(&device_id));

    runtime.restart_device(&device_id).await.unwrap();

    assert!(adapter.in_session_restarts().is_empty());
    assert_eq!(power_stages(&adapter), [FakeSessionStage::Stop, FakeSessionStage::Start]);
}

#[tokio::test]
async fn the_default_restart_stops_then_starts_and_reports_the_new_boot() {
    let device = started_device("default-restart");
    let adapter = Arc::new(FakeSessionAdapter::new(vec![device.clone()]));
    let runtime = runtime_over(&adapter);

    let result = runtime.restart_device(&device.device_id).await.unwrap();

    assert!(!result.was_stopped);
    assert_eq!(result.device.boot_identity.as_deref(), Some("started-default-restart"));
    assert_ne!(result.device.boot_identity, device.boot_identity);
    assert_eq!(power_stages(&adapter), [FakeSessionStage::Stop, FakeSessionStage::Start]);
}

#[tokio::test]
async fn restarting_a_stopped_device_only_starts_it() {
    let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "stopped-restart").unwrap();
    let device = DeviceDescriptor::new(DeviceDescriptorInit::new(
        device_id.clone(),
        "stopped-restart",
        "iOS Test",
        DeviceObservedState::Stopped,
        1,
    ))
    .unwrap();
    let adapter = Arc::new(FakeSessionAdapter::new(vec![device]));
    let runtime = runtime_over(&adapter);

    let result = runtime.restart_device(&device_id).await.unwrap();

    assert!(result.was_stopped);
    assert_eq!(result.device.observed_state, DeviceObservedState::Started);
}

#[tokio::test]
async fn restart_reports_the_resource_that_could_not_prove_absence_and_never_reaches_the_provider() {
    let device = started_device("diagnosed-restart");
    let device_id = device.device_id.clone();
    let adapter = Arc::new(FakeSessionAdapter::new(vec![device]));
    let runtime = runtime_over(&adapter);
    let handle = runtime.open_session(&device_id, &restart_owner("diagnosed-hold")).await.unwrap();
    handle.close();
    adapter.set_fault(
        Some(FakeStageFault::unproven(TrailError::new(TrailErrorCode::Timeout, "Scoped cleanup timed out."))),
        FakeSessionStage::Shutdown,
    );

    let error = runtime.restart_device(&device_id).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::RunnerUnavailable);
    assert_eq!(error.causes, [TrailErrorCode::Timeout]);
    assert!(power_stages(&adapter).is_empty());
}

#[tokio::test]
async fn restart_waits_for_an_in_flight_stop_of_the_same_device() {
    let started = started_device("serialized-restart");
    let coordinator = Arc::new(DeviceLifecycleCoordinator::new());
    let stop_barrier = Arc::new(FakeStageBarrier::new(false));
    let journal = Arc::new(Mutex::new(Vec::<&str>::new()));

    let stop = {
        let (coordinator, barrier, journal, device) =
            (coordinator.clone(), stop_barrier.clone(), journal.clone(), started.clone());
        tokio::spawn(async move {
            coordinator
                .stop(device.device_id.clone(), async move {
                    journal.lock().unwrap().push("stop");
                    barrier.arrive_and_wait().await;
                    Ok(DeviceStopResult { device, already_stopped: false })
                })
                .await
        })
    };
    stop_barrier.wait_for_arrivals(1).await;
    let restart = {
        let (coordinator, journal, device) = (coordinator.clone(), journal.clone(), started.clone());
        tokio::spawn(async move {
            coordinator
                .restart(device.device_id.clone(), async move {
                    journal.lock().unwrap().push("restart");
                    Ok(DeviceRestartResult { device, was_stopped: true })
                })
                .await
        })
    };
    tokio::task::yield_now().await;
    assert_eq!(*journal.lock().unwrap(), ["stop"]);

    stop_barrier.open();
    stop.await.unwrap().unwrap();
    restart.await.unwrap().unwrap();
    assert_eq!(*journal.lock().unwrap(), ["stop", "restart"]);
}
