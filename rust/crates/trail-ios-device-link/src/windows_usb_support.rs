//! What this Windows has of what Apple installs to reach an iPhone by cable. It only reads.

use trail_logging::{Area, LogValue, Logger};
use trail_windows::{ServiceState, UsbDevice, service_state, usb_devices};

use crate::readiness_checks::{IosUsbService, IosWindowsUsbSupport};

static LOG: Logger = Logger::new(Area::Ios, "device.doctor");

const SERVICE: &str = "Apple Mobile Device Service";
const APPLE: u16 = 0x05AC;
/// iPhones, iPads and iPods as they are when switched on. Apple's keyboards and mice are outside it.
const MOBILE_DEVICES: std::ops::RangeInclusive<u16> = 0x1290..=0x12AF;

impl IosWindowsUsbSupport {
    pub fn read() -> Self {
        let service = match service_state(SERVICE) {
            Ok(ServiceState::Missing) => Some(IosUsbService::Missing),
            Ok(ServiceState::Stopped) => Some(IosUsbService::Stopped),
            Ok(ServiceState::Running) => Some(IosUsbService::Running),
            Err(error) => {
                LOG.debug("Apple's USB service could not be read", &[("error", LogValue::error(&error))]);
                None
            }
        };
        let devices = usb_devices().unwrap_or_else(|error| {
            LOG.debug("the USB devices could not be listed", &[("error", LogValue::error(&error))]);
            Vec::new()
        });
        Self { service, device_without_driver: devices.iter().any(lacks_driver) }
    }
}

/// Windows gives an iPhone its own driver for cameras until Windows Update brings Apple's.
fn lacks_driver(device: &UsbDevice) -> bool {
    device.vendor == APPLE
        && MOBILE_DEVICES.contains(&device.product)
        && !device.driver_provider.as_deref().is_some_and(|provider| provider.starts_with("Apple"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn device(vendor: u16, product: u16, provider: Option<&str>) -> UsbDevice {
        UsbDevice { vendor, product, driver_provider: provider.map(str::to_owned) }
    }

    #[test]
    fn only_a_mobile_device_of_apple_needs_apples_driver() {
        assert!(lacks_driver(&device(APPLE, 0x12A8, Some("Microsoft"))));
        assert!(lacks_driver(&device(APPLE, 0x12AB, None)));
        assert!(!lacks_driver(&device(APPLE, 0x12A8, Some("Apple, Inc."))));
        // A keyboard, and a phone of another maker.
        assert!(!lacks_driver(&device(APPLE, 0x024F, Some("Microsoft"))));
        assert!(!lacks_driver(&device(0x18D1, 0x12A8, Some("Microsoft"))));
    }
}
