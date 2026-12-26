//! Concurrent starts of one device share a single transition.

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceLifecycleCoordinator, DeviceObservedState, DeviceStartResult,
};
use trail_session::testing::FakeStageBarrier;

fn device(native: &str) -> DeviceDescriptor {
    let id = DeviceId::new(DeviceNamespace::IosSimulator, native).unwrap();
    let mut init = DeviceDescriptorInit::new(id, native, "iOS Test", DeviceObservedState::Started, 1);
    init.boot_identity = Some(format!("boot-{native}"));
    DeviceDescriptor::new(init).unwrap()
}

#[tokio::test]
async fn concurrent_callers_share_one_in_flight_device_start() {
    let device = device("coalesced");
    let coordinator = Arc::new(DeviceLifecycleCoordinator::new());
    // Counts the invocations and holds each one until released.
    let probe = Arc::new(FakeStageBarrier::new(false));
    let start = || {
        let (coordinator, probe, device) = (coordinator.clone(), probe.clone(), device.clone());
        tokio::spawn(async move {
            coordinator
                .start(device.device_id.clone(), async move {
                    probe.arrive_and_wait().await;
                    Ok(DeviceStartResult { device, already_started: false })
                })
                .await
        })
    };

    let first = start();
    probe.wait_for_arrivals(1).await;
    let second = start();
    tokio::task::yield_now().await;
    probe.open();

    let first = first.await.unwrap().unwrap();
    let second = second.await.unwrap().unwrap();
    assert_eq!(second, first);
    assert_eq!(probe.arrivals(), 1);
}

#[tokio::test]
async fn a_failed_start_is_removed_so_a_retry_can_run() {
    let device = device("retry");
    let coordinator = DeviceLifecycleCoordinator::new();
    let attempts = Arc::new(AtomicUsize::new(0));
    let attempt = || {
        let (attempts, device) = (attempts.clone(), device.clone());
        async move {
            if attempts.fetch_add(1, Ordering::SeqCst) == 0 {
                return Err(TrailError::new(TrailErrorCode::Timeout, "Injected start timeout."));
            }
            Ok(DeviceStartResult { device, already_started: false })
        }
    };

    let error = coordinator.start(device.device_id.clone(), attempt()).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::Timeout);

    let result = coordinator.start(device.device_id.clone(), attempt()).await.unwrap();
    assert_eq!(result.device, device);
    assert_eq!(attempts.load(Ordering::SeqCst), 2);
}
