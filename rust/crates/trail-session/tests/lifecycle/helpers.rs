use trail_base::{DeviceId, DeviceNamespace};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_runtime::{SessionClientKind, SessionOwnerRequest};

use crate::lifecycle::support::owner;

/// A started device whose boot is `boot-<native>`.
pub fn named_device(namespace: DeviceNamespace, native: &str, name: &str, runtime: &str) -> DeviceDescriptor {
    let id = DeviceId::new(namespace, native).expect("a valid fake device id");
    let mut init = DeviceDescriptorInit::new(id, name, runtime, DeviceObservedState::Started, 1);
    init.boot_identity = Some(format!("boot-{native}"));
    DeviceDescriptor::new(init).expect("a valid fake device")
}

/// The test owner `<prefix>-<suffix>` running `operation`, correlated by `correlation-<suffix>`.
pub fn suffixed_owner(prefix: &str, operation: &str, suffix: &str) -> SessionOwnerRequest {
    owner(SessionClientKind::Test, &format!("{prefix}-{suffix}"), operation, &format!("correlation-{suffix}"))
}
