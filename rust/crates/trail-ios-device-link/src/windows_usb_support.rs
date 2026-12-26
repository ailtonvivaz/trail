//! What this Windows has of what Apple installs to reach an iPhone by cable. It only reads.

use trail_logging::{Area, LogValue, Logger};
use trail_windows::{ServiceState, UsbDevice, service_state, usb_devices};

use crate::readiness_checks::{IosUsbService, IosWindowsUsbSupport};

static LOG: Logger = Logger::new(Area::Ios, "device.doctor");

const APPLE: u16 = 0x05AC;
/// iPhones, iPads and iPods as they are when switched on. Apple's keyboards and mice are outside it.
const MOBILE_DEVICES: std::ops::RangeInclusive<u16> = 0x1290..=0x12AF;

impl IosWindowsUsbSupport {
    /// The service's own name, by which Windows starts and stops it.
    pub const SERVICE: &str = "Apple Mobile Device Service";

    pub fn read() -> Self {
        let service = match service_state(Self::SERVICE) {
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
        let drivers: Vec<bool> = devices.iter().filter_map(has_apples_driver).collect();
        Self { service, device_driver: (!drivers.is_empty()).then(|| drivers.iter().all(|has| *has)) }
    }
}

/// `None` for what is not a mobile device of Apple. Windows gives an iPhone its own driver for
/// cameras until Windows Update brings Apple's.
fn has_apples_driver(device: &UsbDevice) -> Option<bool> {
    (device.vendor == APPLE && MOBILE_DEVICES.contains(&device.product))
        .then(|| device.driver_provider.as_deref().is_some_and(|provider| provider.starts_with("Apple")))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn device(vendor: u16, product: u16, provider: Option<&str>) -> UsbDevice {
        UsbDevice { vendor, product, driver_provider: provider.map(str::to_owned) }
    }

    #[test]
    fn only_a_mobile_device_of_apple_needs_apples_driver() {
        assert_eq!(has_apples_driver(&device(APPLE, 0x12A8, Some("Microsoft"))), Some(false));
        assert_eq!(has_apples_driver(&device(APPLE, 0x12AB, None)), Some(false));
        assert_eq!(has_apples_driver(&device(APPLE, 0x12A8, Some("Apple, Inc."))), Some(true));
        // A keyboard, and a phone of another maker.
        assert_eq!(has_apples_driver(&device(APPLE, 0x024F, Some("Microsoft"))), None);
        assert_eq!(has_apples_driver(&device(0x18D1, 0x12A8, Some("Microsoft"))), None);
    }
}
