use trail_base::{DeviceEnvironment, DevicePlatform, TrailResult};

use super::Provider;
use crate::testing::*;
use crate::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceDiscovery, DeviceId, DeviceObservedState,
    DeviceTransport, PhysicalDeviceConnection, PhysicalDeviceDiagnostic, SafeDiagnostic,
};

fn physical(
    transports: &[DeviceTransport],
    active: DeviceTransport,
    state: DeviceObservedState,
    diagnostic: Option<SafeDiagnostic>,
    timestamp: u64,
) -> TrailResult<DeviceDescriptor> {
    let mut init = DeviceDescriptorInit::new(
        id(IosDevice, "00008150-001A2B3C4D5E6F70"),
        "iPhone de Ada",
        "iOS 27.2",
        state,
        timestamp,
    );
    init.diagnostic = diagnostic;
    init.physical_connection = Some(PhysicalDeviceConnection::new(
        transports.iter().copied(),
        active,
        "iPhone18,1",
        None,
        None,
    )?);
    DeviceDescriptor::new(init)
}

fn cabled() -> DeviceDescriptor {
    physical(
        &[DeviceTransport::Usb],
        DeviceTransport::Usb,
        DeviceObservedState::Started,
        None,
        1,
    )
    .unwrap()
}

#[test]
fn every_namespace_names_one_platform_and_environment() {
    for (namespace, platform, environment) in [
        (
            IosSimulator,
            DevicePlatform::Ios,
            DeviceEnvironment::Simulator,
        ),
        (
            AndroidEmulator,
            DevicePlatform::Android,
            DeviceEnvironment::Emulator,
        ),
        (IosDevice, DevicePlatform::Ios, DeviceEnvironment::Physical),
        (
            AndroidDevice,
            DevicePlatform::Android,
            DeviceEnvironment::Physical,
        ),
    ] {
        assert_eq!(namespace.platform(), platform);
        assert_eq!(namespace.environment(), environment);
    }
}

#[test]
fn physical_ids_round_trip_with_their_hardware_identifier() {
    let iphone = id(IosDevice, "00008150-001A2B3C4D5E6F70");
    let phone = id(AndroidDevice, "TESTSERIAL01");
    assert_eq!(iphone.as_str(), "ios-device:00008150-001A2B3C4D5E6F70");
    assert_eq!(phone.as_str(), "android-device:TESTSERIAL01");
    assert_eq!(DeviceId::parse(iphone.as_str()).unwrap(), iphone);
    assert_eq!(DeviceId::parse(phone.as_str()).unwrap(), phone);
}

#[test]
fn a_physical_descriptor_carries_its_connection() {
    let device = physical(
        &[DeviceTransport::Network, DeviceTransport::Usb],
        DeviceTransport::Usb,
        DeviceObservedState::Started,
        None,
        1,
    )
    .unwrap();
    assert_eq!(device.environment, DeviceEnvironment::Physical);
    let connection = device.physical_connection.unwrap();
    assert_eq!(
        connection.transports,
        [DeviceTransport::Usb, DeviceTransport::Network]
    );
    assert_eq!(connection.active_transport, DeviceTransport::Usb);
    assert_eq!(connection.hardware_model, "iPhone18,1");
}

#[test]
fn a_physical_descriptor_without_a_connection_is_rejected() {
    let init = DeviceDescriptorInit::new(
        id(IosDevice, "udid"),
        "iPhone",
        "iOS 27.2",
        DeviceObservedState::Started,
        1,
    );
    assert!(DeviceDescriptor::new(init).is_err());
}

#[test]
fn a_virtual_descriptor_with_a_physical_connection_is_rejected() {
    let mut init = cabled().to_init();
    init.device_id = id(IosSimulator, "sim");
    init.environment = DeviceEnvironment::Simulator;
    init.presence = None;
    assert!(DeviceDescriptor::new(init).is_err());
}

#[test]
fn a_physical_namespace_cannot_claim_a_virtual_environment() {
    let mut init = DeviceDescriptorInit::new(
        id(AndroidDevice, "TESTSERIAL01"),
        "Pixel",
        "Android 17",
        DeviceObservedState::Started,
        1,
    );
    init.environment = DeviceEnvironment::Emulator;
    assert!(DeviceDescriptor::new(init).is_err());
}

#[test]
fn a_connection_needs_its_active_transport_listed_and_a_hardware_model() {
    let usb = DeviceTransport::Usb;
    assert!(
        PhysicalDeviceConnection::new([DeviceTransport::Network], usb, "Pixel 10", None, None)
            .is_err()
    );
    assert!(PhysicalDeviceConnection::new([], usb, "x", None, None).is_err());
    assert!(PhysicalDeviceConnection::new([usb], usb, "", None, None).is_err());
}

#[test]
fn duplicate_transports_collapse_and_keep_a_stable_order() {
    let (usb, network) = (DeviceTransport::Usb, DeviceTransport::Network);
    let connection =
        PhysicalDeviceConnection::new([network, usb, network], network, "Pixel 10", None, None)
            .unwrap();
    assert_eq!(connection.transports, [usb, network]);
}

#[test]
fn a_physical_device_is_never_observed_stopped() {
    let result = physical(
        &[DeviceTransport::Usb],
        DeviceTransport::Usb,
        DeviceObservedState::Stopped,
        None,
        1,
    );
    assert!(result.is_err());
}

#[test]
fn a_physical_device_that_is_not_ready_must_say_why() {
    let unavailable = |diagnostic| {
        physical(
            &[DeviceTransport::Usb],
            DeviceTransport::Usb,
            DeviceObservedState::Unavailable,
            diagnostic,
            1,
        )
    };
    assert!(unavailable(None).is_err());
    let untrusted =
        unavailable(Some(PhysicalDeviceDiagnostic::DeviceUntrusted.diagnostic())).unwrap();
    assert_eq!(untrusted.diagnostic.unwrap().code, "device_untrusted");
}

#[test]
fn physical_diagnostic_codes_are_stable_wire_values() {
    use PhysicalDeviceDiagnostic as D;
    for (diagnostic, code) in [
        (D::DeviceUntrusted, "device_untrusted"),
        (D::DeviceDisconnected, "device_disconnected"),
        (D::DeveloperModeDisabled, "developer_mode_disabled"),
        (D::DeveloperDiskImageMissing, "ddi_missing"),
        (D::OsVersionUnsupported, "os_version_unsupported"),
        (D::BlockedByVendor, "blocked_by_oem"),
        (D::RequiresUnlock, "requires_unlock"),
        (D::PhysicalUnsupported, "physical_unsupported"),
        (D::MediaSessionBusy, "media_session_busy"),
        (D::MediaSessionTaken, "media_session_taken"),
        (
            D::AccessibilityServiceUnresponsive,
            "accessibility_service_unresponsive",
        ),
        (D::ScreenOff, "screen_off"),
    ] {
        assert_eq!(diagnostic.as_str(), code);
        assert_eq!(diagnostic.diagnostic().code, code);
        assert!(!diagnostic.diagnostic().message.is_empty());
    }
}

#[tokio::test]
async fn a_transport_change_is_a_new_observation_not_an_identity_conflict() {
    let usb = physical(
        &[DeviceTransport::Usb],
        DeviceTransport::Usb,
        DeviceObservedState::Started,
        None,
        10,
    )
    .unwrap();
    let network = physical(
        &[DeviceTransport::Network],
        DeviceTransport::Network,
        DeviceObservedState::Started,
        None,
        20,
    )
    .unwrap();
    assert!(!usb.has_same_observation(&network));

    let snapshot =
        DeviceDiscovery::new(vec![Provider::listing("ios-device", vec![network.clone()])])
            .discover()
            .await;
    assert_eq!(snapshot.devices, [network]);
    assert!(snapshot.diagnostics.is_empty());
}

#[test]
fn physical_devices_sort_after_virtual_devices_of_the_same_platform() {
    let simulator = device(
        IosSimulator,
        "sim",
        "Z simulator",
        DeviceObservedState::Started,
    );
    assert!(simulator.deterministic_cmp(&cabled()).is_lt());
}

#[test]
fn the_physical_connection_survives_json() {
    let device = physical(
        &[DeviceTransport::Usb, DeviceTransport::Network],
        DeviceTransport::Network,
        DeviceObservedState::Started,
        None,
        1,
    )
    .unwrap();
    let decoded: DeviceDescriptor =
        serde_json::from_str(&serde_json::to_string(&device).unwrap()).unwrap();
    assert_eq!(decoded, device);
}
