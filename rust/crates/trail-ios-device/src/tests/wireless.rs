//! Use over Wi-Fi from the cable, and `wireless_set_up` of the descriptor.

use std::collections::HashSet;
use std::sync::Arc;
use std::time::Duration;

use trail_base::testing::FakeRuntimeClock;
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode};
use trail_device::{DeviceDiscoveryProvider as _, PhysicalDeviceWirelessUsing as _, WirelessOnPlugPolicy};
use trail_ios_device_link::{IosLockdownFailure, IosLockdownValues, IosWirelessEnabling};
use trail_session::SessionAdapter as _;

use super::fakes::{FakeLockdown, FakeUsbMuxd, PHONE, Switches, adapter, ready_values};
use crate::IosDeviceAdapter;

fn phone_id() -> DeviceId {
    DeviceId::new(DeviceNamespace::IosDevice, PHONE).unwrap()
}

/// `network`: the phone is also alive on the network (usbmuxd's own network entries are ignored).
fn wireless_adapter(
    server: &FakeUsbMuxd,
    lockdown: Arc<FakeLockdown>,
    wireless: Option<Arc<Switches>>,
    policy: Option<Arc<WirelessOnPlugPolicy>>,
    network: bool,
) -> Arc<IosDeviceAdapter> {
    adapter(server, lockdown, Arc::new(FakeRuntimeClock::new(0)), |parts| {
        parts.wireless = wireless.map(|wireless| wireless as Arc<dyn IosWirelessEnabling>);
        if let Some(policy) = policy {
            parts.wireless_on_plug = policy;
        }
        if network {
            parts.presence.set_network_presence(PHONE, Some("192.0.2.2".into()));
        }
    })
}

fn ready() -> Arc<FakeLockdown> {
    FakeLockdown::new(Ok(ready_values()))
}

fn detail<'a>(error: &'a TrailError, key: &str) -> Option<&'a str> {
    error.details.iter().find(|detail| detail.key == key).map(|detail| detail.value.as_str())
}

#[tokio::test]
async fn on_the_cable_it_turns_the_switches_on_and_the_plug_counts_as_handled() {
    let server = FakeUsbMuxd::new(&[(1, PHONE)]);
    let wireless = Arc::new(Switches::default());
    // Setting on and device owned: discovery would turn the switches on by itself, once.
    let policy = Arc::new(WirelessOnPlugPolicy::new(true));
    policy.set_owned(HashSet::from([phone_id()]));
    let adapter = wireless_adapter(&server, ready(), Some(wireless.clone()), Some(policy), false);

    adapter.use_wireless_connection(&phone_id()).await.unwrap();
    assert_eq!(wireless.calls(), [PHONE]);

    adapter.discover_devices().await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(wireless.calls(), [PHONE], "the explicit request marked the plug handled");
    adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn with_the_setting_off_the_request_still_works() {
    let server = FakeUsbMuxd::new(&[(1, PHONE)]);
    let wireless = Arc::new(Switches::default());
    let adapter = wireless_adapter(&server, ready(), Some(wireless.clone()), None, false);
    adapter.use_wireless_connection(&phone_id()).await.unwrap();
    assert_eq!(wireless.calls(), [PHONE]);
    adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn a_device_already_reachable_over_wifi_is_left_alone() {
    let server = FakeUsbMuxd::new(&[(1, PHONE)]);
    let wireless = Arc::new(Switches::default());
    let adapter = wireless_adapter(&server, ready(), Some(wireless.clone()), None, true);
    adapter.use_wireless_connection(&phone_id()).await.unwrap();
    assert!(wireless.calls().is_empty());
    adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn a_device_usbmuxd_does_not_list_is_not_found() {
    let server = FakeUsbMuxd::new(&[]);
    let adapter = wireless_adapter(&server, ready(), Some(Arc::default()), None, false);
    let error = adapter.use_wireless_connection(&phone_id()).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DeviceNotFound);
    adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn a_refusal_maps_to_its_diagnostic_and_a_later_request_tries_again() {
    let server = FakeUsbMuxd::new(&[(1, PHONE)]);
    for (failure, diagnostic) in [
        (IosLockdownFailure::Locked("locked".into()), "requires_unlock"),
        (IosLockdownFailure::Untrusted("pairing".into()), "device_untrusted"),
        (IosLockdownFailure::NotFound("gone".into()), "wireless_needs_cable"),
    ] {
        let wireless = Arc::new(Switches::default());
        wireless.fail_with(Some(failure));
        let adapter = wireless_adapter(&server, ready(), Some(wireless.clone()), None, false);
        let error = adapter.use_wireless_connection(&phone_id()).await.unwrap_err();
        assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
        assert_eq!(detail(&error, "diagnostic"), Some(diagnostic));
        // Not handled: the same adapter turns it on once the device answers.
        wireless.fail_with(None);
        adapter.use_wireless_connection(&phone_id()).await.unwrap();
        assert_eq!(wireless.calls(), [PHONE, PHONE]);
        adapter.shutdown_adapter().await;
    }
}

#[tokio::test]
async fn without_the_library_it_is_unavailable_and_other_devices_are_not_found() {
    let server = FakeUsbMuxd::new(&[(1, PHONE)]);
    let bare = wireless_adapter(&server, ready(), None, None, false);
    let error = bare.use_wireless_connection(&phone_id()).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    bare.shutdown_adapter().await;

    let adapter = wireless_adapter(&server, ready(), Some(Arc::default()), None, false);
    for (namespace, identifier) in
        [(DeviceNamespace::AndroidDevice, "TESTSERIAL01"), (DeviceNamespace::IosDevice, "00008150-FFFFFFFFFFFFFFFF")]
    {
        let id = DeviceId::new(namespace, identifier).unwrap();
        let error = adapter.use_wireless_connection(&id).await.unwrap_err();
        assert_eq!(error.code, TrailErrorCode::DeviceNotFound);
    }
    adapter.shutdown_adapter().await;
}

fn switches_read(connections: Option<bool>, debugging: Option<bool>) -> Arc<FakeLockdown> {
    FakeLockdown::new(Ok(IosLockdownValues {
        wifi_connections_enabled: connections,
        wifi_debugging_enabled: debugging,
        ..ready_values()
    }))
}

fn unreadable() -> Arc<FakeLockdown> {
    FakeLockdown::new(Err(IosLockdownFailure::Other("unreadable".into())))
}

async fn set_up(adapter: &IosDeviceAdapter) -> Option<bool> {
    let devices = adapter.discover_devices().await.unwrap();
    devices.first().unwrap().physical_connection.as_ref().unwrap().wireless_set_up
}

#[tokio::test]
async fn both_switches_on_is_set_up_and_nothing_is_written() {
    let server = FakeUsbMuxd::new(&[(1, PHONE)]);
    let wireless = Arc::new(Switches::default());
    let lockdown = switches_read(Some(true), Some(true));
    let adapter = wireless_adapter(&server, lockdown, Some(wireless.clone()), None, false);
    assert_eq!(set_up(&adapter).await, Some(true));
    assert!(wireless.calls().is_empty());
    adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn a_switch_off_is_not_set_up() {
    let server = FakeUsbMuxd::new(&[(1, PHONE)]);
    for (connections, debugging) in [(false, true), (true, false), (false, false)] {
        let lockdown = switches_read(Some(connections), Some(debugging));
        let adapter = wireless_adapter(&server, lockdown, Some(Arc::default()), None, false);
        assert_eq!(set_up(&adapter).await, Some(false));
        adapter.shutdown_adapter().await;
    }
}

#[tokio::test]
async fn turning_the_switches_on_makes_it_set_up_and_signals_the_catalog() {
    let server = FakeUsbMuxd::new(&[(1, PHONE)]);
    let lockdown = switches_read(Some(false), Some(false));
    let adapter = wireless_adapter(&server, lockdown, Some(Arc::default()), None, false);
    assert_eq!(set_up(&adapter).await, Some(false));
    let mut changes = adapter.catalog_changes();
    adapter.use_wireless_connection(&phone_id()).await.unwrap();
    assert!(tokio::time::timeout(Duration::from_secs(5), changes.next()).await.expect("no signal").is_some());
    assert_eq!(set_up(&adapter).await, Some(true));
    adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn a_lockdown_read_that_fails_or_reports_nothing_leaves_it_unknown() {
    let server = FakeUsbMuxd::new(&[(1, PHONE)]);
    for lockdown in [unreadable(), switches_read(None, None)] {
        let adapter = wireless_adapter(&server, lockdown, Some(Arc::default()), None, false);
        assert_eq!(set_up(&adapter).await, None);
        adapter.shutdown_adapter().await;
    }
}

#[tokio::test]
async fn a_phone_reachable_over_the_network_is_set_up() {
    let server = FakeUsbMuxd::new(&[]);
    let adapter = wireless_adapter(&server, unreadable(), Some(Arc::default()), None, true);
    assert_eq!(set_up(&adapter).await, Some(true));
    adapter.shutdown_adapter().await;
}
