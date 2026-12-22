//! Android physical device inventory.

mod support;

use support::{first, identity, moto, observe};
use trail_device::{DeviceTransport, PhysicalDeviceDiagnostic};

const BOTH: [&str; 2] = ["TESTSERIAL01", "192.0.2.116:43007"];

#[test]
fn usb_and_wifi_transports_of_one_serial_are_one_device_with_usb_active() {
    let devices = observe(
        "TESTSERIAL01             device usb:1245184X model:moto_g54_5G transport_id:55\n\
         192.0.2.116:43007   device model:moto_g54_5G transport_id:56\n\
         emulator-5554          device model:sdk_gphone64_arm64 transport_id:43",
        &BOTH.map(|serial| (serial, moto())),
    );
    assert_eq!(devices.len(), 1);
    let device = &devices[0];
    assert_eq!(device.device_id.as_str(), "android-device:TESTSERIAL01");
    let transports: Vec<_> = device.routes.iter().map(|route| route.transport).collect();
    assert_eq!(transports, [DeviceTransport::Usb, DeviceTransport::Network]);
    assert_eq!(device.active_route().map(|route| route.adb_serial.as_str()), Some("TESTSERIAL01"));
    let connection = device.connection().expect("connection");
    assert_eq!(connection.transports, [DeviceTransport::Usb, DeviceTransport::Network]);
    assert_eq!(connection.active_transport, DeviceTransport::Usb);
    assert_eq!(connection.hardware_model, "moto g54 5G");
    assert_eq!(device.diagnostic(), None);
}

#[test]
fn after_unplugging_usb_the_same_device_stays_on_wifi() {
    let device = first(
        "192.0.2.116:43007 device model:moto_g54_5G transport_id:56",
        &[("192.0.2.116:43007", moto())],
    );
    assert_eq!(device.device_id.as_str(), "android-device:TESTSERIAL01");
    assert_eq!(device.active_route().map(|route| route.transport), Some(DeviceTransport::Network));
}

#[test]
fn an_unauthorized_usb_device_is_present_untrusted_and_identified_by_its_usb_serial() {
    let device = first("TESTSERIAL01 unauthorized usb:1245184X transport_id:44", &[]);
    assert_eq!(device.device_id.as_str(), "android-device:TESTSERIAL01");
    assert_eq!(device.active_route(), None);
    assert_eq!(device.connection(), None);
    let diagnostic = device.diagnostic().expect("diagnostic");
    assert_eq!(diagnostic.code, PhysicalDeviceDiagnostic::DeviceUntrusted.as_str());
    assert_eq!(
        diagnostic.message,
        "Unlock the phone and allow USB debugging: check \"Always allow from this computer\", then tap Allow."
    );
    assert_eq!(device.model, None);
}

#[test]
fn an_offline_route_is_a_disconnected_device_and_says_to_check_cable_or_network() {
    let diagnostic = first("TESTSERIAL01 offline usb:1245184X transport_id:53", &[]).diagnostic().expect("diagnostic");
    assert_eq!(diagnostic.code, PhysicalDeviceDiagnostic::DeviceDisconnected.as_str());
    assert_eq!(
        diagnostic.message,
        "The phone is not answering over adb. Check the cable or the Wi-Fi network; Trail reconnects on its own."
    );
}

#[test]
fn no_permissions_tells_the_person_to_replug_or_restart_adb() {
    let diagnostic = first(
        "TESTSERIAL01 no permissions (user in plugdev group; are your udev rules wrong?); \
         see [http://developer.android.com/tools/device.html] usb:1 transport_id:44",
        &[],
    )
    .diagnostic()
    .expect("diagnostic");
    assert_eq!(diagnostic.code, PhysicalDeviceDiagnostic::DeviceUntrusted.as_str());
    assert_eq!(
        diagnostic.message,
        "The adb server has no permission to use this USB device. Unplug and plug the phone again; \
         if it persists, restart the adb server."
    );
}

#[test]
fn an_mdns_transport_is_identified_by_the_serial_in_its_instance_name_before_it_is_read() {
    let device = first("adb-TESTSERIAL01-aBcDeF._adb-tls-connect._tcp offline transport_id:9", &[]);
    assert_eq!(device.serial_number, "TESTSERIAL01");
    assert_eq!(device.routes[0].transport, DeviceTransport::Network);
}

#[test]
fn unread_network_addresses_emulators_and_identities_of_unusable_routes_are_ignored() {
    let devices = observe(
        "192.0.2.116:43007 offline transport_id:56\nemulator-5554 device transport_id:43",
        &["192.0.2.116:43007", "emulator-5554"].map(|serial| (serial, moto())),
    );
    assert_eq!(devices, []);
}

#[test]
fn an_emulator_reached_over_tcp_is_not_a_physical_device() {
    let mut emulator = identity("EMULATOR36X1", "Google", "sdk_gphone64_arm64", "16", 36);
    emulator.is_emulator = true;
    assert_eq!(observe("127.0.0.1:5555 device transport_id:7", &[("127.0.0.1:5555", emulator)]), []);
}

#[test]
fn two_different_devices_stay_apart_and_sort_by_identity() {
    let devices = observe(
        "TESTSERIAL01 device usb:1 transport_id:1\nA1B2 device usb:2 transport_id:2",
        &[("TESTSERIAL01", moto()), ("A1B2", identity("A1B2", "Google", "Pixel 10", "17", 37))],
    );
    let serials: Vec<_> = devices.iter().map(|device| device.serial_number.as_str()).collect();
    assert_eq!(serials, ["A1B2", "TESTSERIAL01"]);
}
