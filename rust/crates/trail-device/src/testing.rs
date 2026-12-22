//! Device descriptors for tests.

use crate::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceEnvironment, DeviceId, DeviceObservedState,
    DevicePresence, DeviceTransport, PhysicalDeviceConnection, PhysicalDeviceDiagnostic,
};

pub use crate::DeviceNamespace::{self, AndroidDevice, AndroidEmulator, IosDevice, IosSimulator};

/// # Panics
///
/// When `native` is empty.
pub fn id(namespace: DeviceNamespace, native: &str) -> DeviceId {
    DeviceId::new(namespace, native).expect("a test device id has a native identifier")
}

/// A valid descriptor in the given state: a physical one is connected by cable, or disconnected when
/// the state is `Unavailable`.
///
/// # Panics
///
/// When the combination is one a descriptor refuses.
pub fn device(
    namespace: DeviceNamespace,
    native: &str,
    name: &str,
    state: DeviceObservedState,
) -> DeviceDescriptor {
    let mut init = DeviceDescriptorInit::new(id(namespace, native), name, "test", state, 1);
    init.boot_identity = Some(format!("boot-{native}"));
    if namespace.environment() == DeviceEnvironment::Physical {
        if state == DeviceObservedState::Unavailable {
            init.presence = Some(DevicePresence::Disconnected);
            init.diagnostic = Some(PhysicalDeviceDiagnostic::DeviceDisconnected.diagnostic());
        } else {
            init.physical_connection = Some(
                PhysicalDeviceConnection::new(
                    [DeviceTransport::Usb],
                    DeviceTransport::Usb,
                    "model",
                    None,
                    None,
                )
                .expect("a test connection is valid"),
            );
            if state != DeviceObservedState::Started {
                init.diagnostic = Some(PhysicalDeviceDiagnostic::DeviceUntrusted.diagnostic());
            }
        }
    }
    DeviceDescriptor::new(init).expect("a test descriptor is valid")
}

/// The details of an error as pairs.
pub fn details(error: &trail_base::TrailError) -> Vec<(&str, &str)> {
    error
        .details
        .iter()
        .map(|detail| (detail.key.as_str(), detail.value.as_str()))
        .collect()
}
