use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use tokio::sync::{mpsc, oneshot};
use trail_base::{TrailError, TrailErrorCode};

use crate::testing::*;
use crate::{
    DeviceDescriptor, DeviceLifecycleCoordinator, DeviceObservedState, DeviceStartResult,
    DeviceStopResult,
};

fn started(native: &str) -> DeviceDescriptor {
    device(IosSimulator, native, native, DeviceObservedState::Started)
}

#[tokio::test]
async fn concurrent_callers_share_one_start() {
    let device = started("coalesced");
    let coordinator = DeviceLifecycleCoordinator::new();
    let invocations = Arc::new(AtomicUsize::new(0));
    let (entered, mut arrival) = mpsc::unbounded_channel();
    let (release, released) = oneshot::channel::<()>();

    let start = |released: Option<oneshot::Receiver<()>>| {
        let coordinator = coordinator.clone();
        let device = device.clone();
        let invocations = invocations.clone();
        let entered = entered.clone();
        tokio::spawn(async move {
            let id = device.device_id.clone();
            coordinator
                .start(id, async move {
                    invocations.fetch_add(1, Ordering::SeqCst);
                    let _ = entered.send(());
                    if let Some(released) = released {
                        let _ = released.await;
                    }
                    Ok(DeviceStartResult {
                        device,
                        already_started: false,
                    })
                })
                .await
        })
    };

    let first = start(Some(released));
    arrival.recv().await;
    let second = start(None);
    tokio::task::yield_now().await;
    release.send(()).unwrap();

    let (first, second) = (
        first.await.unwrap().unwrap(),
        second.await.unwrap().unwrap(),
    );
    assert_eq!(first, second);
    assert_eq!(invocations.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn a_failed_start_does_not_block_a_retry() {
    let device = started("retry");
    let coordinator = DeviceLifecycleCoordinator::new();
    let failed = coordinator
        .start(device.device_id.clone(), async {
            Err(TrailError::new(
                TrailErrorCode::Timeout,
                "Injected start timeout.",
            ))
        })
        .await;
    assert_eq!(failed.unwrap_err().code, TrailErrorCode::Timeout);

    let result = DeviceStartResult {
        device: device.clone(),
        already_started: false,
    };
    let retried = coordinator
        .start(device.device_id.clone(), async move { Ok(result) })
        .await
        .unwrap();
    assert_eq!(retried.device, device);
}

#[tokio::test]
async fn a_stop_waits_for_the_start_in_flight() {
    let device = started("ordered");
    let coordinator = DeviceLifecycleCoordinator::new();
    let order = Arc::new(std::sync::Mutex::new(Vec::new()));
    let (entered, arrival) = oneshot::channel::<()>();
    let (release, released) = oneshot::channel::<()>();

    let start = {
        let (coordinator, device, order) = (coordinator.clone(), device.clone(), order.clone());
        tokio::spawn(async move {
            let id = device.device_id.clone();
            coordinator
                .start(id, async move {
                    let _ = entered.send(());
                    let _ = released.await;
                    crate::locked(&order).push("start");
                    Ok(DeviceStartResult {
                        device,
                        already_started: false,
                    })
                })
                .await
        })
    };
    arrival.await.unwrap();
    let stop = {
        let (coordinator, device, order) = (coordinator.clone(), device.clone(), order.clone());
        tokio::spawn(async move {
            let id = device.device_id.clone();
            coordinator
                .stop(id, async move {
                    crate::locked(&order).push("stop");
                    Ok(DeviceStopResult {
                        device,
                        already_stopped: false,
                    })
                })
                .await
        })
    };
    tokio::task::yield_now().await;
    release.send(()).unwrap();
    start.await.unwrap().unwrap();
    stop.await.unwrap().unwrap();
    assert_eq!(*crate::locked(&order), ["start", "stop"]);
}
