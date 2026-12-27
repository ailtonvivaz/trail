//! Android physical device descriptor.

use crate::support;

use support::{first, identity, moto};
use trail_android_device::{AndroidDeviceDescriptorMapper, AndroidDeviceIdentity, AndroidPhysicalDeviceObservation};
use trail_device::{
    DeviceDescriptor, DeviceEnvironment, DeviceObservedState, DeviceTransport, DiagnosticField,
    PhysicalDeviceDiagnostic,
};

const LINE: &str = "TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:44";
const BOTH: &str = "TESTSERIAL01 device usb:1 transport_id:55\n192.0.2.116:43007 device transport_id:56";

fn map(observation: &AndroidPhysicalDeviceObservation) -> DeviceDescriptor {
    AndroidDeviceDescriptorMapper::descriptor(observation, None, 1).expect("descriptor")
}

fn read(identity: AndroidDeviceIdentity) -> DeviceDescriptor {
    map(&first(LINE, &[("TESTSERIAL01", identity)]))
}

fn marketed() -> AndroidDeviceIdentity {
    let mut identity = identity("TESTSERIAL01", "Xiaomi", "23129RAA4G", "14", 34);
    identity.market_name = Some("Redmi Note 13".to_owned());
    identity
}

fn both(wifi_transport: &str) -> AndroidPhysicalDeviceObservation {
    first(&BOTH.replace("56", wifi_transport), &[("TESTSERIAL01", moto()), ("192.0.2.116:43007", moto())])
}

#[test]
fn a_trusted_phone_over_usb_is_started_named_by_the_device_with_its_android_version() {
    let device = read(moto());
    assert_eq!(device.device_id.as_str(), "android-device:TESTSERIAL01");
    assert_eq!(device.environment, DeviceEnvironment::Physical);
    assert_eq!(device.observed_state, DeviceObservedState::Started);
    assert_eq!(device.diagnostic, None);
    assert_eq!(device.name, "moto g54 5G");
    assert_eq!(device.runtime, "Android 15");
    let connection = device.physical_connection.expect("connection");
    assert_eq!(connection.active_transport, DeviceTransport::Usb);
    assert_eq!(connection.transports, [DeviceTransport::Usb]);
}

#[test]
fn the_model_name_is_the_vendors_market_name_when_it_sets_one_else_the_model() {
    assert_eq!(read(moto()).model_name.as_deref(), Some("moto g54 5G"));
    let device = read(marketed());
    assert_eq!(device.model_name.as_deref(), Some("Redmi Note 13"));
    assert_eq!(device.hardware_model.as_deref(), Some("23129RAA4G"));
}

#[test]
fn the_manufacturer_is_what_the_device_reports_and_absent_before_the_identity_is_read_or_when_empty() {
    assert_eq!(read(moto()).manufacturer.as_deref(), Some("motorola"));
    assert_eq!(read(marketed()).manufacturer.as_deref(), Some("Xiaomi"));
    assert_eq!(map(&first(LINE, &[])).manufacturer, None);
    assert_eq!(read(identity("TESTSERIAL01", "", "", "14", 34)).manufacturer, None);
}

#[test]
fn before_its_identity_is_read_the_phone_is_named_by_adbs_model_attribute() {
    let device = map(&first(LINE, &[]));
    assert_eq!(device.name, "moto g54 5G");
    assert_eq!(device.runtime, "Android");
    assert_eq!(device.observed_state, DeviceObservedState::Started);
}

#[test]
fn a_phone_that_has_not_authorized_this_computer_is_unavailable_and_untrusted() {
    let device = map(&first("TESTSERIAL01 unauthorized usb:1 transport_id:44", &[]));
    assert_eq!(device.observed_state, DeviceObservedState::Unavailable);
    assert_eq!(
        device.diagnostic.map(|diagnostic| diagnostic.code),
        Some(PhysicalDeviceDiagnostic::DeviceUntrusted.as_str().to_owned())
    );
    assert_eq!(device.name, "TESTSERIAL01");
    assert_eq!(device.physical_connection.map(|connection| connection.active_transport), Some(DeviceTransport::Usb));
}

#[test]
fn an_offline_phone_is_unavailable_and_disconnected() {
    let device = map(&first("TESTSERIAL01 offline usb:1 transport_id:44", &[]));
    assert_eq!(device.observed_state, DeviceObservedState::Unavailable);
    assert_eq!(
        device.diagnostic.map(|diagnostic| diagnostic.code),
        Some(PhysicalDeviceDiagnostic::DeviceDisconnected.as_str().to_owned())
    );
}

#[test]
fn android_below_the_runners_minimum_api_level_is_unsupported_and_names_the_minimum() {
    let old = identity("OLD1", "x", "Old", "7.1", 25);
    let device = map(&first("OLD1 device usb:1 transport_id:9", &[("OLD1", old)]));
    assert_eq!(device.observed_state, DeviceObservedState::Unavailable);
    let diagnostic = device.diagnostic.expect("diagnostic");
    assert_eq!(diagnostic.code, PhysicalDeviceDiagnostic::OsVersionUnsupported.as_str());
    assert_eq!(diagnostic.message, "Trail needs Android 8.0 (API 26) or later on this device.");
    assert!(diagnostic.fields.contains(&DiagnosticField::new("sdkLevel", "25")));
}

#[test]
fn an_empty_model_on_the_device_falls_back_to_adbs_model_attribute_never_an_empty_name() {
    let blank = identity("DEV1", "", "", "14", 34);
    let device = map(&first("DEV1 device usb:1 model:Board_X transport_id:3", &[("DEV1", blank.clone())]));
    assert_eq!(device.name, "Board X");
    let unnamed = map(&first("DEV1 device usb:1 transport_id:3", &[("DEV1", blank)]));
    assert_eq!(unnamed.name, "DEV1");
    assert_eq!(unnamed.physical_connection.map(|connection| connection.hardware_model).as_deref(), Some("unknown"));
}

#[test]
fn with_usb_and_wifi_together_usb_is_the_active_transport() {
    let connection = map(&both("56")).physical_connection.expect("connection");
    assert_eq!(connection.transports, [DeviceTransport::Usb, DeviceTransport::Network]);
    assert_eq!(connection.active_transport, DeviceTransport::Usb);
}

#[test]
fn wireless_set_up_follows_the_network_route_without_asking_the_phone() {
    let cable_only = first("TESTSERIAL01 device usb:1 transport_id:55", &[("TESTSERIAL01", moto())]);
    let off = map(&cable_only).physical_connection.expect("connection");
    assert_eq!(off.wireless_set_up, Some(false));
    assert_eq!(cable_only.connection().expect("connection").wireless_set_up, Some(false));
    let both = both("56");
    assert_eq!(map(&both).physical_connection.expect("connection").wireless_set_up, Some(true));
    assert_eq!(both.connection().expect("connection").wireless_set_up, Some(true));
}

#[test]
fn a_session_on_wifi_shows_wifi_in_use_and_a_gone_route_falls_back_to_usb() {
    let observation = both("56");
    let wifi = observation.routes.iter().find(|route| route.transport == DeviceTransport::Network).expect("wifi");
    let on_wifi = AndroidDeviceDescriptorMapper::descriptor(&observation, Some(wifi), 1).expect("descriptor");
    let connection = on_wifi.physical_connection.expect("connection");
    assert_eq!(connection.transports, [DeviceTransport::Usb, DeviceTransport::Network]);
    assert_eq!(connection.active_transport, DeviceTransport::Network);
    // The Wi‑Fi route reconnected (new transport id): the Session's route is over.
    let stale = AndroidDeviceDescriptorMapper::descriptor(&both("57"), Some(wifi), 1).expect("descriptor");
    assert_eq!(stale.physical_connection.map(|connection| connection.active_transport), Some(DeviceTransport::Usb));
}
