//! Device descriptors for tests.

use serde_json::json;
use trail_api::{DeviceDescriptor, DeviceObservedState};

use crate::DeviceId;
pub(crate) use crate::DeviceNamespace::{self, AndroidEmulator, IosDevice, IosSimulator};

pub(crate) fn id(namespace: DeviceNamespace, native: &str) -> DeviceId {
    DeviceId::new(namespace, native).expect("valid test device id")
}

pub(crate) fn device(
    namespace: DeviceNamespace,
    native: &str,
    name: &str,
    state: DeviceObservedState,
) -> DeviceDescriptor {
    serde_json::from_value(json!({
        "deviceId": id(namespace, native).as_str(),
        "reference": "00000000",
        "platform": namespace.platform(),
        "environment": namespace.environment(),
        "name": name,
        "runtime": "test",
        "observedState": state,
        "bootIdentity": format!("boot-{native}"),
        "sessionReadiness": "notProbed",
        "observedMonotonicNanoseconds": 1,
    }))
    .expect("valid test descriptor")
}

pub(crate) fn details(error: &trail_api::TrailError) -> Vec<(&str, &str)> {
    error
        .details
        .iter()
        .map(|detail| (detail.key.as_str(), detail.value.as_str()))
        .collect()
}
