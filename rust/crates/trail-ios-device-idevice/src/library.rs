use trail_device::DeviceTransport;
use trail_logging::LogValue;

use crate::native;

/// The ABI of the device library this side was written for; a library with another one is refused.
pub struct TrailIdeviceLibrary;

impl TrailIdeviceLibrary {
    pub const EXPECTED_ABI_VERSION: u32 = 21;

    /// The `transport` argument of the library's UDID-based calls: 0 = USB, 1 = network.
    pub(crate) fn transport_code(transport: DeviceTransport) -> u32 {
        match transport {
            DeviceTransport::Usb => 0,
            DeviceTransport::Network => 1,
        }
    }

    /// The ABI of the linked library, for the Doctor's `idevice_library` check.
    pub fn linked_abi_version() -> u32 {
        native::abi_version()
    }

    /// Whether the linked library speaks `EXPECTED_ABI_VERSION`; logs the mismatch once per call.
    pub(crate) fn is_compatible() -> bool {
        let linked = native::abi_version();
        if linked == Self::EXPECTED_ABI_VERSION {
            return true;
        }
        crate::LIBRARY_LOG.warning(
            "trail-idevice ABI mismatch",
            &[("linked", LogValue::public(linked)), ("expected", LogValue::public(Self::EXPECTED_ABI_VERSION))],
        );
        false
    }
}
