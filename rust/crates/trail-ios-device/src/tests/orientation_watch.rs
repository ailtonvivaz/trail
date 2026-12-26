use std::sync::{Arc, Mutex};
use std::time::Duration;

use trail_base::testing::FakeRuntimeClock;
use trail_ios_device_contracts::IosDeviceOrientationState;
use trail_runtime::DevicePhysicalOrientation as Held;

use super::fakes::locked;
use crate::{IosDeviceOrientationRead, IosDeviceOrientationWatch};

const INTERVAL: u64 = 500_000_000;

/// The device's answer, and how many reads it got.
struct Device(Mutex<(Held, usize)>);

impl Device {
    fn reads(&self) -> usize {
        locked(&self.0).1
    }

    fn hold(&self, orientation: Held) {
        locked(&self.0).0 = orientation;
    }
}

fn watch() -> (IosDeviceOrientationWatch, Arc<Device>, Arc<FakeRuntimeClock>) {
    let device = Arc::new(Device(Mutex::new((Held::Portrait, 0))));
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let asked = device.clone();
    let read: IosDeviceOrientationRead = Arc::new(move || {
        let answer = {
            let mut state = locked(&asked.0);
            state.1 += 1;
            state.0
        };
        let non_flat = if answer == Held::FaceUp { Held::LandscapeLeft } else { answer };
        Box::pin(std::future::ready(Ok(IosDeviceOrientationState {
            orientation: answer,
            non_flat_orientation: non_flat,
            locked: false,
        })))
    });
    let watch = IosDeviceOrientationWatch::with_interval("udid", clock.clone(), Duration::from_millis(500), read);
    (watch, device, clock)
}

#[tokio::test]
async fn the_first_read_asks_the_device_once() {
    let (watch, device, _clock) = watch();
    assert_eq!(watch.current().await, Some(Held::Portrait));
    assert_eq!(watch.current().await, Some(Held::Portrait));
    assert_eq!(device.reads(), 1);
}

#[tokio::test]
async fn nothing_is_read_with_nobody_observing() {
    let (watch, device, _clock) = watch();
    assert_eq!(device.reads(), 0);
    watch.finish();
}

#[tokio::test]
async fn a_turn_by_hand_signals_the_observers_at_the_next_read() {
    let (watch, device, clock) = watch();
    let mut changes = watch.changes();
    changes.next().await; // the first reading: where the device already is
    clock.wait_for_pending_sleeps(1).await;

    device.hold(Held::LandscapeRight);
    clock.advance_by(INTERVAL);

    changes.next().await;
    assert_eq!(watch.current().await, Some(Held::LandscapeRight));
    watch.finish();
}

#[tokio::test]
async fn lying_face_up_is_not_a_change() {
    let (watch, device, clock) = watch();
    watch.record(Held::LandscapeLeft);
    device.hold(Held::FaceUp);
    let mut changes = watch.changes();
    clock.wait_for_pending_sleeps(1).await;
    clock.advance_by(INTERVAL);
    clock.wait_for_pending_sleeps(1).await;

    // A turn Trail makes is the next signal: the face-up reads signalled nothing.
    watch.record(Held::Portrait);
    changes.next().await;
    assert_eq!(watch.current().await, Some(Held::Portrait));
    watch.finish();
}

#[tokio::test]
async fn the_last_observer_leaving_stops_the_reads() {
    let (watch, device, clock) = watch();
    let mut changes = watch.changes();
    changes.next().await;
    clock.wait_for_pending_sleeps(1).await;
    drop(changes);
    // The poll task is aborted when the runtime gets to it.
    while clock.pending_sleeps() > 0 {
        tokio::task::yield_now().await;
    }
    let reads = device.reads();
    clock.advance_by(INTERVAL * 4);
    tokio::task::yield_now().await;
    assert_eq!(device.reads(), reads);
    watch.finish();
}
