#![cfg(target_os = "macos")]

use std::path::Path;
use std::sync::Arc;

use trail_ios_toolchain::{
    IosSimulatorGuestService, IosSimulatorGuestServiceAvailability, IosSimulatorGuestServices, PropertyList,
};

fn services(
    present: &'static [IosSimulatorGuestService],
    core_simulator_version: &'static str,
) -> IosSimulatorGuestServices {
    IosSimulatorGuestServices {
        file_exists: Arc::new(move |path: &Path| {
            present.iter().any(|service| IosSimulatorGuestServices::path_of(*service) == path)
        }),
        read_property_list: Arc::new(move |path: &Path| {
            (path == Path::new(IosSimulatorGuestServices::CORE_SIMULATOR_INFO_PATH)).then(|| {
                PropertyList::from_iter([(
                    "CFBundleShortVersionString".to_owned(),
                    plist::Value::from(core_simulator_version),
                )])
            })
        }),
    }
}

#[test]
fn an_xcode_27_host_ships_the_whole_dt_family() {
    let services = services(&IosSimulatorGuestService::ALL, "1174.20");
    for service in IosSimulatorGuestService::ALL {
        assert_eq!(services.availability(service), IosSimulatorGuestServiceAvailability::Available);
    }
    assert!(services.has_core_device_services());
}

#[test]
fn an_xcode_26_host_ships_none_of_it() {
    let services = services(&[], "1051.17.7");
    for service in IosSimulatorGuestService::ALL {
        assert_eq!(services.availability(service), IosSimulatorGuestServiceAvailability::Missing);
    }
    assert!(!services.has_core_device_services());
}
