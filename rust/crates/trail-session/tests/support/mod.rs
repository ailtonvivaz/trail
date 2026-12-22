//! Devices, owners and runtimes the test targets share.

#![allow(dead_code, reason = "every test target includes this module and uses a different part of it")]

use std::sync::Arc;

use trail_base::{DeviceId, DeviceNamespace, SharedClock, TrailResult};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_runtime::{SessionClientKind, SessionOwnerRequest};

use trail_session::testing::{FakeIdGenerator, FakeRuntimeClock};
use trail_session::{RuntimeCoordinator, RuntimeCoordinatorConfiguration, SessionAdapter};

pub fn device_id(native: &str) -> DeviceId {
    DeviceId::new(DeviceNamespace::IosSimulator, native).expect("a valid fake device id")
}

/// A started iOS Simulator named "iPhone" with the boot `boot`.
pub fn started_device(device_id: &DeviceId, boot: &str) -> DeviceDescriptor {
    let mut init = DeviceDescriptorInit::new(device_id.clone(), "iPhone", "iOS", DeviceObservedState::Started, 1);
    init.boot_identity = Some(boot.to_owned());
    DeviceDescriptor::new(init).expect("a valid fake device")
}

pub fn owner(kind: SessionClientKind, instance: &str, operation: &str, correlation: &str) -> SessionOwnerRequest {
    SessionOwnerRequest::new(kind, instance, operation, correlation, None).expect("a valid owner")
}

pub fn test_owner(name: &str) -> SessionOwnerRequest {
    owner(SessionClientKind::Test, name, "test.hold", name)
}

pub struct Harness {
    pub runtime: Arc<RuntimeCoordinator>,
    pub clock: Arc<FakeRuntimeClock>,
}

/// A runtime over `adapters` with a fake clock at `now` and counting ids.
pub fn runtime_with(adapters: Vec<Arc<dyn SessionAdapter>>, now: u64) -> TrailResult<Harness> {
    let clock = Arc::new(FakeRuntimeClock::new(now));
    let mut configuration = RuntimeCoordinatorConfiguration::new("daemon", adapters);
    configuration.clock = clock.clone() as SharedClock;
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    Ok(Harness { runtime: RuntimeCoordinator::new(configuration)?, clock })
}
