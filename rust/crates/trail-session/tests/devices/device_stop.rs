//! Stopping a device: one transition at a time, after its Session is gone.

use std::sync::{Arc, Mutex};

use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailErrorDetail};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceLifecycleCoordinator, DeviceObservedState, DeviceStartResult,
    DeviceStopResult,
};
use trail_runtime::{SessionClientKind, SessionOwnerRequest, SessionReadiness};
use trail_session::RuntimeCoordinator;
use trail_session::testing::{FakeSessionAdapter, FakeSessionStage, FakeStageBarrier, FakeStageFault};

use crate::support::{owner, runtime_with};

fn started_device(native: &str) -> DeviceDescriptor {
    let id = DeviceId::new(DeviceNamespace::IosSimulator, native).unwrap();
    let mut init = DeviceDescriptorInit::new(id, native, "iOS Test", DeviceObservedState::Started, 1);
    init.boot_identity = Some(format!("boot-{native}"));
    init.session_readiness = SessionReadiness::Ready;
    DeviceDescriptor::new(init).unwrap()
}

fn stop_owner(operation: &str) -> SessionOwnerRequest {
    owner(SessionClientKind::Test, "device-stop-tests", operation, &format!("corr-{operation}"))
}

fn runtime_over(adapter: &Arc<FakeSessionAdapter>) -> Arc<RuntimeCoordinator> {
    runtime_with(vec![adapter.clone()], 0).unwrap().runtime
}

#[tokio::test]
async fn stop_waits_for_an_in_flight_start_of_the_same_device() {
    let started = started_device("serialized-lifecycle");
    let stopped = DeviceDescriptor::new(DeviceDescriptorInit::new(
        started.device_id.clone(),
        started.name.clone(),
        started.runtime.clone(),
        DeviceObservedState::Stopped,
        2,
    ))
    .unwrap();
    let coordinator = Arc::new(DeviceLifecycleCoordinator::new());
    let start_barrier = Arc::new(FakeStageBarrier::new(false));
    let journal = Arc::new(Mutex::new(Vec::<&str>::new()));

    let start = {
        let (coordinator, barrier, journal, device) =
            (coordinator.clone(), start_barrier.clone(), journal.clone(), started.clone());
        tokio::spawn(async move {
            coordinator
                .start(device.device_id.clone(), async move {
                    journal.lock().unwrap().push("start");
                    barrier.arrive_and_wait().await;
                    Ok(DeviceStartResult { device, already_started: false })
                })
                .await
        })
    };
    start_barrier.wait_for_arrivals(1).await;
    let stop = {
        let (coordinator, journal, device_id) = (coordinator.clone(), journal.clone(), started.device_id.clone());
        tokio::spawn(async move {
            coordinator
                .stop(device_id, async move {
                    journal.lock().unwrap().push("stop");
                    Ok(DeviceStopResult { device: stopped, already_stopped: false })
                })
                .await
        })
    };
    tokio::task::yield_now().await;
    assert_eq!(*journal.lock().unwrap(), ["start"]);

    start_barrier.open();
    start.await.unwrap().unwrap();
    stop.await.unwrap().unwrap();
    assert_eq!(*journal.lock().unwrap(), ["start", "stop"]);
}

#[tokio::test]
async fn concurrent_stops_coalesce_into_one_provider_transition() {
    let device = started_device("coalesced-stop");
    let adapter = Arc::new(FakeSessionAdapter::new(vec![device.clone()]));
    let barrier = adapter.barrier(FakeSessionStage::Stop);
    barrier.close();
    let runtime = runtime_over(&adapter);
    let stop = || {
        let (runtime, device_id) = (runtime.clone(), device.device_id.clone());
        tokio::spawn(async move { runtime.stop_device(&device_id).await })
    };

    let first = stop();
    barrier.wait_for_arrivals(1).await;
    let second = stop();
    tokio::task::yield_now().await;
    barrier.open();

    let first = first.await.unwrap().unwrap();
    let second = second.await.unwrap().unwrap();
    assert_eq!(first, second);
    assert!(!first.already_stopped);
    assert_eq!(first.device.observed_state, DeviceObservedState::Stopped);
    let stops = adapter.recorded_events().iter().filter(|event| event.stage == FakeSessionStage::Stop).count();
    assert_eq!(stops, 1);
}

#[tokio::test]
async fn stop_fences_admission_and_tears_down_the_session_before_the_provider() {
    let device = started_device("fenced-stop");
    let device_id = device.device_id.clone();
    let adapter = Arc::new(FakeSessionAdapter::new(vec![device]));
    let runtime = runtime_over(&adapter);
    let handle = runtime.open_session(&device_id, &stop_owner("hold")).await.unwrap();

    let stop = {
        let (runtime, device_id) = (runtime.clone(), device_id.clone());
        tokio::spawn(async move { runtime.stop_device(&device_id).await })
    };
    let mut observed_fence = false;
    for _ in 0..100 {
        if observed_fence {
            break;
        }
        match runtime.open_session(&device_id, &stop_owner("late")).await {
            Ok(late) => {
                late.close();
                tokio::task::yield_now().await;
            }
            Err(error) => observed_fence = error.code == TrailErrorCode::DeviceNotReady,
        }
    }
    assert!(observed_fence);

    handle.close();
    let result = stop.await.unwrap().unwrap();
    assert_eq!(result.device.observed_state, DeviceObservedState::Stopped);
    assert!(adapter.resource_ledger().is_empty());

    let events = adapter.recorded_events();
    let sequence = |stage| events.iter().find(|event| event.stage == stage).unwrap().sequence;
    assert!(sequence(FakeSessionStage::ShutdownComplete) < sequence(FakeSessionStage::Stop));
    assert!(runtime.session_snapshots().is_empty());
}

#[tokio::test]
async fn stop_reports_the_resource_that_could_not_prove_absence() {
    let device = started_device("diagnosed-stop");
    let device_id = device.device_id.clone();
    let adapter = Arc::new(FakeSessionAdapter::new(vec![device]));
    let runtime = runtime_over(&adapter);
    let handle = runtime.open_session(&device_id, &stop_owner("diagnosed-hold")).await.unwrap();
    handle.close();
    adapter.set_fault(
        Some(FakeStageFault::unproven(TrailError::new(TrailErrorCode::Timeout, "Scoped cleanup timed out."))),
        FakeSessionStage::Shutdown,
    );

    let error = runtime.stop_device(&device_id).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::RunnerUnavailable);
    assert!(error.retryable);
    assert_eq!(error.causes, [TrailErrorCode::Timeout]);
    assert_eq!(error.details.first(), Some(&TrailErrorDetail::new("deviceId", device_id.as_str())));
    assert!(error.details.iter().any(|detail| detail.key == "cleanupResource" && !detail.value.is_empty()));
    assert!(error.details.contains(&TrailErrorDetail::new("cleanupCode", "timeout")));
}
