use std::sync::Arc;

use tokio_util::sync::CancellationToken;
use trail_base::{DeviceId, DeviceNamespace, SharedClock, TrailErrorCode};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState, DeviceTransport, PhysicalDeviceConnection,
};

use crate::testing::{FakeIdGenerator, FakeRuntimeClock, FakeSessionAdapter};
use crate::{RuntimeCoordinator, RuntimeCoordinatorConfiguration};

fn physical_device() -> DeviceDescriptor {
    let id = DeviceId::new(DeviceNamespace::IosDevice, "usage-iphone").unwrap();
    let mut init = DeviceDescriptorInit::new(id, "usage-iphone", "iOS 27.1", DeviceObservedState::Started, 1);
    init.boot_identity = Some("boot-usage-iphone".to_owned());
    init.physical_connection = Some(
        PhysicalDeviceConnection::new([DeviceTransport::Usb], DeviceTransport::Usb, "iPhone18,1", None, None).unwrap(),
    );
    DeviceDescriptor::new(init).unwrap()
}

#[tokio::test]
async fn a_keeper_task_cancelled_by_a_withdrawal_cannot_turn_the_use_request_back_on() {
    let device = physical_device();
    let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
        "fake-ios-device",
        DeviceNamespace::IosDevice,
        vec![device.clone()],
        None,
        None,
        None,
    ));
    let mut configuration = RuntimeCoordinatorConfiguration::new("daemon", vec![adapter]);
    configuration.clock = Arc::new(FakeRuntimeClock::new(0)) as SharedClock;
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    let runtime = RuntimeCoordinator::new(configuration).unwrap();
    let slot = runtime.slot(&device.device_id).unwrap();

    // Cancelled before it reaches the slot: the write is refused.
    let cancelled = CancellationToken::new();
    cancelled.cancel();
    let error = slot.request_usage_for_keeper(&cancelled).unwrap_err();
    assert_eq!(error.code, TrailErrorCode::Cancelled);
    assert!(!slot.is_usage_requested());

    // A live task sets it, and a withdrawal then clears it for good.
    slot.request_usage_for_keeper(&CancellationToken::new()).unwrap();
    assert!(slot.is_usage_requested());
    slot.set_usage_requested(false);
    assert!(!slot.is_usage_requested());
    runtime.shutdown().await;
}

/// A clock whose sleeps return at once, already at their deadline.
struct ImmediateDeadlineClock(std::sync::Mutex<u64>);

#[async_trait::async_trait]
impl trail_base::RuntimeClock for ImmediateDeadlineClock {
    fn now(&self) -> u64 {
        *self.0.lock().unwrap()
    }

    async fn sleep_until(&self, deadline_nanoseconds: u64) {
        let mut now = self.0.lock().unwrap();
        *now = (*now).max(deadline_nanoseconds);
    }
}

/// Has a sample ready for every call.
struct ReadyVisualSubscription(trail_runtime::PlatformVisualSample);

#[async_trait::async_trait]
impl trail_runtime::PlatformVisualObservationSubscription for ReadyVisualSubscription {
    async fn latest(&self) -> Result<trail_runtime::PlatformVisualSample, trail_base::TrailError> {
        Ok(self.0.clone())
    }

    fn cancel(&self) {}
}

#[tokio::test]
async fn an_immediately_available_visual_sample_wins_a_deadline_tie() {
    let geometry = trail_runtime::ScreenGeometry::new(
        trail_runtime::ScreenRect::new(0.0, 0.0, 100.0, 200.0).unwrap(),
        Some(trail_runtime::ScreenPixelSize::new(200, 400).unwrap()),
        2.0,
        None,
        None,
        None,
    )
    .unwrap();
    let sample = trail_runtime::PlatformVisualSample::new(
        trail_runtime::ScreenStreamEpoch::new(1).unwrap(),
        1,
        1,
        geometry,
        vec![7; trail_runtime::visual_observation_limits::SAMPLE_BYTE_COUNT],
    )
    .unwrap();
    let subscription = ReadyVisualSubscription(sample.clone());
    let clock = ImmediateDeadlineClock(std::sync::Mutex::new(10));

    let received = super::output::latest_visual_sample(&subscription, 10, &clock, None).await.unwrap();

    assert_eq!(received, sample);
}
