use std::sync::Arc;
use std::time::Duration;

use trail_base::{TrailError, TrailErrorCode};
use trail_device::{DeviceTransport, LocalNetworkIntent};

use super::fake_usbmuxd::{FakeMuxDevice, FakeUsbMuxdServer};
use super::pause;
use crate::device_registry::{IosDeviceRegistry, IosPresentDevice};
use crate::presence_monitor::IosDevicePresenceMonitor;
use crate::usbmuxd_client::{UsbMuxdClient, UsbMuxdDevice, UsbMuxdEvent};
use crate::usbmuxd_wire;

const PHONE: &str = "00008130-001A2B3C4D5E6F78";
const OTHER: &str = "00008140-00FFEEDDCCBBAA99";

fn device(mux_id: i64, udid: &str, transport: DeviceTransport) -> UsbMuxdDevice {
    UsbMuxdDevice::new(mux_id, udid, transport)
}

fn attached(mux_id: i64, udid: &str) -> UsbMuxdEvent {
    UsbMuxdEvent::Attached(device(mux_id, udid, DeviceTransport::Usb))
}

fn monitor(server: &FakeUsbMuxdServer, grace: Duration) -> IosDevicePresenceMonitor {
    IosDevicePresenceMonitor::new(
        UsbMuxdClient::new(server.path.clone()),
        Duration::from_millis(20),
        grace,
        None,
        Arc::new(LocalNetworkIntent::default()),
    )
}

fn udids(devices: &[IosPresentDevice]) -> Vec<&str> {
    devices.iter().map(|device| device.udid.as_str()).collect()
}

fn is_transport_error(error: &TrailError) -> bool {
    error.code == TrailErrorCode::HostTransportUnavailable
}

#[test]
fn the_wire_header_is_16_little_endian_bytes_and_the_body_a_plist() {
    let mut body = plist::Dictionary::new();
    body.insert("MessageType".to_owned(), "ListDevices".into());
    let data = usbmuxd_wire::encode(body, 7).unwrap();
    let header = usbmuxd_wire::decode_header(&data[..usbmuxd_wire::HEADER_LENGTH]).unwrap();
    assert_eq!(header.length as usize, data.len());
    assert_eq!((header.version, header.message, header.tag), (1, 8, 7));
    let body = usbmuxd_wire::decode_body(&data[usbmuxd_wire::HEADER_LENGTH..]).unwrap();
    assert_eq!(body.get("MessageType").and_then(plist::Value::as_string), Some("ListDevices"));
}

#[test]
fn a_corrupt_length_is_refused_instead_of_allocated() {
    let bytes: Vec<u8> = [u32::MAX, 1, 8, 1].iter().flat_map(|field| field.to_le_bytes()).collect();
    assert!(is_transport_error(&usbmuxd_wire::decode_header(&bytes).unwrap_err()));
}

#[tokio::test]
async fn list_devices_returns_every_entry_usb_and_network() {
    let server = FakeUsbMuxdServer::new(vec![
        FakeMuxDevice::usb(1, PHONE),
        FakeMuxDevice::network(2, PHONE),
        FakeMuxDevice::network(3, OTHER),
    ]);
    let devices = UsbMuxdClient::new(server.path.clone()).list_devices().await.unwrap();
    assert_eq!(devices.len(), 3);
    assert!(devices.contains(&device(1, PHONE, DeviceTransport::Usb)));
    assert!(devices.contains(&device(3, OTHER, DeviceTransport::Network)));
}

#[tokio::test]
async fn mobile_identity_uses_only_the_attached_usb_route_of_that_phone() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/117
    let server = FakeUsbMuxdServer::new(vec![
        FakeMuxDevice::usb(1, PHONE),
        FakeMuxDevice::network(2, PHONE),
        FakeMuxDevice::usb(3, OTHER),
    ]);
    server.mobile(1, [7; 64]);
    let monitor = monitor(&server, Duration::ZERO);
    monitor.current_devices().await.unwrap();
    assert_eq!(monitor.mobile_usb_identity(PHONE).await, Some([7; 64]));
    assert_eq!(monitor.mobile_usb_identity(OTHER).await, None);
    server.mobile(2, [8; 64]);
    assert_eq!(monitor.mobile_usb_identity(PHONE).await, None);
    monitor.stop();
}

#[tokio::test]
async fn a_serial_number_that_is_not_a_real_udid_is_ignored() {
    let bad = ["../x", "a/b", "..", "00008130-001A2B3C4D5E6F78/../../x", "short", "00008130_001A2B3C4D5E6F78"];
    let mut devices: Vec<_> = (10..).zip(bad).map(|(mux_id, udid)| FakeMuxDevice::usb(mux_id, udid)).collect();
    devices.push(FakeMuxDevice::usb(1, PHONE));
    let server = FakeUsbMuxdServer::new(devices);
    let devices = UsbMuxdClient::new(server.path.clone()).list_devices().await.unwrap();
    assert_eq!(devices, [device(1, PHONE, DeviceTransport::Usb)]);
}

#[tokio::test]
async fn an_unreachable_usbmuxd_is_a_host_transport_error() {
    let error = UsbMuxdClient::new("/tmp/trail-no-such-usbmuxd").list_devices().await.unwrap_err();
    assert!(is_transport_error(&error));
}

#[tokio::test]
async fn listen_replays_what_is_attached_then_streams_attach_and_detach() {
    let server = FakeUsbMuxdServer::new(vec![FakeMuxDevice::usb(1, PHONE)]);
    let mut events = UsbMuxdClient::new(server.path.clone()).listen().await;

    assert_eq!(events.next().await.unwrap(), Some(attached(1, PHONE)));
    server.attach(FakeMuxDevice::network(2, OTHER));
    assert_eq!(events.next().await.unwrap(), Some(UsbMuxdEvent::Attached(device(2, OTHER, DeviceTransport::Network))));
    server.detach(1);
    assert_eq!(events.next().await.unwrap(), Some(UsbMuxdEvent::Detached { mux_id: 1 }));
}

#[tokio::test]
async fn listen_ends_with_an_error_when_usbmuxd_drops_the_connection() {
    let server = FakeUsbMuxdServer::new(Vec::new());
    let mut events = UsbMuxdClient::new(server.path.clone()).listen().await;
    server.attach(FakeMuxDevice::usb(1, PHONE));
    events.next().await.unwrap();
    server.drop_clients();
    assert!(is_transport_error(&events.next().await.unwrap_err()));
}

#[test]
fn usbmuxd_network_entries_are_ignored_by_the_registry() {
    let mut registry = IosDeviceRegistry::new();
    let mut network = device(2, PHONE, DeviceTransport::Network);
    network.network_address = Some("10.0.0.2".to_owned());
    registry.apply(&UsbMuxdEvent::Attached(network.clone()));
    assert!(registry.devices().is_empty());
    registry.replace_all(&[device(3, OTHER, DeviceTransport::Network)]);
    assert!(registry.devices().is_empty());
    registry.replace_all(&[device(1, PHONE, DeviceTransport::Usb), network]);
    let devices = registry.devices();
    assert_eq!(devices.len(), 1);
    assert_eq!(devices[0].transports, [DeviceTransport::Usb]);
    assert_eq!(devices[0].network_address, None);
}

#[test]
fn usb_and_direct_wifi_of_one_phone_merge_into_one_device() {
    let mut registry = IosDeviceRegistry::new();
    registry.set_network(PHONE, Some("10.0.0.2".to_owned()));
    let first = registry.devices();
    assert_eq!(first.len(), 1);
    assert_eq!(first[0].transports, [DeviceTransport::Network]);
    assert_eq!(first[0].active_transport(), DeviceTransport::Network);
    assert_eq!(first[0].network_address.as_deref(), Some("10.0.0.2"));

    registry.apply(&attached(1, PHONE));
    let both = registry.devices();
    assert_eq!(both.len(), 1);
    assert_eq!(both[0].transports, [DeviceTransport::Usb, DeviceTransport::Network]);
    assert_eq!(both[0].active_transport(), DeviceTransport::Usb);
    assert_eq!(both[0].attach_generation, first[0].attach_generation);

    registry.apply(&UsbMuxdEvent::Detached { mux_id: 1 });
    assert_eq!(registry.devices()[0].transports, [DeviceTransport::Network]);
    assert_eq!(registry.devices()[0].attach_generation, first[0].attach_generation);

    registry.set_network(PHONE, None);
    assert!(registry.devices().is_empty());
}

#[test]
fn a_phone_lost_on_wifi_comes_back_as_a_new_attach_unless_the_cable_holds_it() {
    let mut registry = IosDeviceRegistry::new();
    let address = Some("10.0.0.2".to_owned());
    registry.set_network(PHONE, address.clone());
    let first = registry.devices()[0].attach_generation;
    registry.set_network(PHONE, address.clone());
    assert_eq!(registry.devices()[0].attach_generation, first);
    registry.set_network(PHONE, None);
    assert!(registry.devices().is_empty());
    registry.set_network(PHONE, Some("10.0.0.9".to_owned()));
    assert_ne!(registry.devices()[0].attach_generation, first);
    assert_eq!(registry.devices()[0].network_address.as_deref(), Some("10.0.0.9"));

    // With the cable attached the generation is the cable's: Wi-Fi coming and going does not touch it.
    registry.apply(&attached(1, PHONE));
    let with_cable = registry.devices()[0].attach_generation;
    registry.set_network(PHONE, None);
    registry.set_network(PHONE, address);
    assert_eq!(registry.devices()[0].attach_generation, with_cable);
}

#[test]
fn usbmuxd_going_away_drops_the_cable_entries_and_keeps_the_wifi_ones() {
    let mut registry = IosDeviceRegistry::new();
    registry.apply(&attached(1, PHONE));
    registry.set_network(PHONE, Some("10.0.0.2".to_owned()));
    registry.set_network(OTHER, Some("10.0.0.3".to_owned()));
    let generation = |registry: &IosDeviceRegistry| {
        registry.devices().into_iter().find(|device| device.udid == OTHER).unwrap().attach_generation
    };
    let before = generation(&registry);
    registry.clear();
    let transports: Vec<_> = registry.devices().into_iter().map(|device| device.transports).collect();
    assert_eq!(transports, [vec![DeviceTransport::Network], vec![DeviceTransport::Network]]);
    assert_eq!(generation(&registry), before);
}

#[test]
fn a_replug_gets_a_new_attach_generation_and_a_duplicate_detach_is_ignored() {
    let mut registry = IosDeviceRegistry::new();
    registry.apply(&attached(1, PHONE));
    let before = registry.devices()[0].attach_generation;
    registry.apply(&UsbMuxdEvent::Detached { mux_id: 1 });
    registry.apply(&UsbMuxdEvent::Detached { mux_id: 1 });
    registry.apply(&attached(5, PHONE));
    assert_ne!(registry.devices()[0].attach_generation, before);
}

#[tokio::test]
async fn the_monitor_reads_a_snapshot_follows_listen_and_reconnects() {
    let server = FakeUsbMuxdServer::new(vec![FakeMuxDevice::usb(1, PHONE)]);
    let monitor = monitor(&server, IosDevicePresenceMonitor::DEFAULT_USB_REENUMERATION_GRACE);

    assert_eq!(udids(&monitor.current_devices().await.unwrap()), [PHONE]);
    let mut signals = monitor.changes();

    // A Network entry of usbmuxd changes nothing: the next signal is the cable one.
    server.attach(FakeMuxDevice::network(2, PHONE));
    server.attach(FakeMuxDevice::usb(3, OTHER));
    signals.next().await;
    let devices = monitor.current_devices().await.unwrap();
    assert_eq!(devices.len(), 2);
    assert_eq!(devices[0].transports, [DeviceTransport::Usb]);

    server.detach(3);
    signals.next().await;
    assert_eq!(udids(&monitor.current_devices().await.unwrap()), [PHONE]);

    // usbmuxd restarts: the monitor clears, reconnects and re-reads the snapshot.
    server.drop_clients();
    signals.next().await;
    server.attach(FakeMuxDevice::usb(9, OTHER));
    let mut found = false;
    for _ in 0..100 {
        found = udids(&monitor.current_devices().await.unwrap()).contains(&OTHER);
        if found {
            break;
        }
        pause(20).await;
    }
    assert!(found);
    monitor.stop();
}

#[tokio::test]
async fn an_expected_usb_reenumeration_absorbs_a_brief_detach_and_expires_on_a_real_unplug() {
    let server = FakeUsbMuxdServer::new(vec![FakeMuxDevice::usb(1, PHONE)]);
    let monitor = monitor(&server, Duration::from_millis(150));

    let initial = monitor.current_devices().await.unwrap();
    assert_eq!(udids(&initial), [PHONE]);
    let generation = initial[0].attach_generation;

    monitor.expect_usb_reenumeration(PHONE, Duration::from_secs(5));
    assert!(monitor.is_expecting_usb_reenumeration(PHONE));
    server.detach(1);
    pause(40).await;
    let during = monitor.current_devices().await.unwrap();
    assert_eq!(udids(&during), [PHONE]);
    assert_eq!(during[0].transports, [DeviceTransport::Usb]);
    assert_eq!(during[0].attach_generation, generation);

    server.attach(FakeMuxDevice::usb(2, PHONE));
    pause(200).await;
    let after = monitor.current_devices().await.unwrap();
    assert_eq!(udids(&after), [PHONE]);
    assert_eq!(after[0].attach_generation, generation);

    // A real unplug without a re-attach expires after the grace and removes the device.
    server.detach(2);
    let mut gone = false;
    for _ in 0..100 {
        gone = monitor.current_devices().await.unwrap().is_empty();
        if gone {
            break;
        }
        pause(20).await;
    }
    assert!(gone);
    monitor.stop();
}

/// Where a usbmuxd would listen in `directory`, with none there.
#[cfg(unix)]
fn unserved_path(directory: &tempfile::TempDir) -> String {
    directory.path().join("usbmuxd").to_string_lossy().into_owned()
}

#[cfg(windows)]
fn unserved_path(_: &tempfile::TempDir) -> String {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    listener.local_addr().unwrap().to_string()
}

#[tokio::test]
async fn a_usbmuxd_that_only_runs_with_a_device_lists_none_while_it_is_off() {
    let directory = tempfile::tempdir().unwrap();
    let path = unserved_path(&directory);
    // A finished usbmuxd leaves its socket behind.
    for leaves_socket in [false, true] {
        if leaves_socket {
            #[cfg(unix)]
            drop(std::os::unix::net::UnixListener::bind(&path).unwrap());
        }
        let always_on = UsbMuxdClient::new(path.clone());
        assert!(is_transport_error(&always_on.list_devices().await.unwrap_err()));
        let only_with_devices = always_on.runs_only_with_devices(directory.path());
        assert_eq!(only_with_devices.list_devices().await.unwrap(), Vec::new());
    }
}

#[tokio::test]
async fn a_usbmuxd_that_is_off_still_has_its_pair_records() {
    let directory = tempfile::tempdir().unwrap();
    let write = |name: &str, key: &str, value: &str| {
        let mut record = plist::Dictionary::new();
        record.insert(key.to_owned(), value.into());
        plist::Value::Dictionary(record).to_file_xml(directory.path().join(name)).unwrap();
    };
    write(&format!("{PHONE}.plist"), "HostID", "HOST-1");
    write("SystemConfiguration.plist", "SystemBUID", "BUID-1");
    let client = UsbMuxdClient::new(unserved_path(&directory)).runs_only_with_devices(directory.path());

    assert_eq!(client.paired_udids(), [PHONE]);
    let record = client.read_pair_record(PHONE).await.unwrap().unwrap();
    assert_eq!(record.host_id, "HOST-1");
    assert_eq!(record.data, std::fs::read(directory.path().join(format!("{PHONE}.plist"))).unwrap());
    assert_eq!(client.read_pair_record(OTHER).await.unwrap(), None);
    assert_eq!(client.read_pair_record("SystemConfiguration").await.unwrap(), None);

    write(&format!("{OTHER}.plist"), "HostCertificate", "x");
    assert!(is_transport_error(&client.read_pair_record(OTHER).await.unwrap_err()));
}

/// Only Linux starts it with the cable, and only there is it a file to watch.
#[cfg(unix)]
#[tokio::test]
async fn a_usbmuxd_that_starts_with_the_first_cable_is_noticed_when_its_socket_appears() {
    let directory = FakeUsbMuxdServer::directory();
    let client = UsbMuxdClient::new(FakeUsbMuxdServer::path_in(&directory)).runs_only_with_devices(directory.path());
    // No retry on a timer within this test.
    let retry = Duration::from_secs(3600);
    let intent = Arc::new(LocalNetworkIntent::default());
    let monitor = IosDevicePresenceMonitor::new(client, retry, Duration::ZERO, None, intent);
    let mut signals = monitor.changes();
    assert_eq!(monitor.current_devices().await.unwrap(), []);

    let _server = FakeUsbMuxdServer::start_in(directory, vec![FakeMuxDevice::usb(1, PHONE)]);
    signals.next().await;
    assert_eq!(udids(&monitor.current_devices().await.unwrap()), [PHONE]);
    monitor.stop();
}
