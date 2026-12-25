use std::sync::Arc;
use std::time::Duration;

use trail_base::testing::FakeRuntimeClock;
use trail_base::{DeviceId, DeviceNamespace, TrailErrorCode};
use trail_device::{DeviceDescriptor, DeviceDiscoveryProvider as _, DeviceObservedState, PhysicalDeviceDiagnostic};
use trail_ios_device_link::{IosLockdownFailure, IosLockdownValues};
use trail_session::SessionAdapter as _;

use super::fakes::{FakeLockdown, FakeUsbMuxd, PHONE, adapter, ready_values};
use crate::IosDeviceAdapter;

/// Longer than the wait before a failed lockdown read is tried again.
const AFTER_RETRY_WINDOW: u64 = 3_000_000_001;

fn clock() -> Arc<FakeRuntimeClock> {
    Arc::new(FakeRuntimeClock::new(0))
}

fn untrusted() -> IosLockdownFailure {
    IosLockdownFailure::Untrusted("no pairing record".into())
}

fn phone_id() -> DeviceId {
    DeviceId::new(DeviceNamespace::IosDevice, PHONE).unwrap()
}

async fn devices(adapter: &IosDeviceAdapter) -> Vec<DeviceDescriptor> {
    adapter.discover_devices().await.unwrap()
}

/// usbmuxd events arrive over a socket: asks until the catalog shows them.
async fn wait_for(adapter: &IosDeviceAdapter, ready: impl Fn(&[DeviceDescriptor]) -> bool) {
    tokio::time::timeout(Duration::from_secs(5), async {
        while !ready(&devices(adapter).await) {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("the catalog never showed the change");
}

fn state_of(devices: &[DeviceDescriptor]) -> Option<DeviceObservedState> {
    devices.first().map(|device| device.observed_state)
}

#[tokio::test]
async fn restart_is_rejected_before_opening_a_connection_to_the_phone() {
    let server = FakeUsbMuxd::new(&[(1, PHONE)]);
    let lockdown = FakeLockdown::new(Ok(ready_values()));
    let adapter = adapter(&server, lockdown.clone(), clock(), |_| {});
    let error = adapter.check_restart(&phone_id()).unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(lockdown.reads(), 0);
    adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn a_paired_phone_is_discovered_and_its_lockdown_values_are_cached_per_attach() {
    let server = FakeUsbMuxd::new(&[(1, PHONE)]);
    let lockdown = FakeLockdown::new(Ok(ready_values()));
    let adapter = adapter(&server, lockdown.clone(), clock(), |_| {});

    let first = devices(&adapter).await;
    let second = devices(&adapter).await;
    let ids: Vec<&str> = first.iter().map(|device| device.device_id.as_str()).collect();
    assert_eq!(ids, [format!("ios-device:{PHONE}")]);
    assert_eq!(first, second);
    assert_eq!(first[0].observed_state, DeviceObservedState::Started);
    assert_eq!(lockdown.reads(), 1);

    // Replug: a new attach generation reads lockdown again.
    server.detach(1);
    wait_for(&adapter, |devices| devices.is_empty()).await;
    server.attach(2, PHONE);
    wait_for(&adapter, |devices| devices.len() == 1).await;
    assert_eq!(lockdown.reads(), 2);
    adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn a_paired_event_reads_the_phone_again_with_no_replug() {
    let server = FakeUsbMuxd::new(&[(1, PHONE)]);
    let lockdown = FakeLockdown::new(Err(untrusted()));
    let adapter = adapter(&server, lockdown.clone(), clock(), |_| {});
    assert_eq!(state_of(&devices(&adapter).await), Some(DeviceObservedState::Unavailable));

    lockdown.answer(Ok(ready_values()));
    // The clock does not move: only the event makes the adapter ask lockdown again.
    assert_eq!(state_of(&devices(&adapter).await), Some(DeviceObservedState::Unavailable));
    let reads = lockdown.reads();
    tokio::time::timeout(Duration::from_secs(5), async {
        while server.listener_count() == 0 {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("nothing listens to usbmuxd");
    server.pair(1);

    wait_for(&adapter, |devices| state_of(devices) == Some(DeviceObservedState::Started)).await;
    assert_eq!(lockdown.reads(), reads + 1);
    adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn an_untrusted_phone_is_retried_after_a_while_not_on_every_read() {
    let server = FakeUsbMuxd::new(&[(1, PHONE)]);
    let lockdown = FakeLockdown::new(Err(untrusted()));
    let clock = clock();
    let adapter = adapter(&server, lockdown.clone(), clock.clone(), |_| {});

    let first = devices(&adapter).await;
    assert_eq!(first[0].observed_state, DeviceObservedState::Unavailable);
    assert_eq!(
        first[0].diagnostic.as_ref().map(|diagnostic| diagnostic.code.as_str()),
        Some(PhysicalDeviceDiagnostic::DeviceUntrusted.as_str())
    );
    devices(&adapter).await;
    assert_eq!(lockdown.reads(), 1);

    // The user taps Trust: no usbmuxd event, but the next read after the window sees it.
    lockdown.answer(Ok(ready_values()));
    clock.advance_by(AFTER_RETRY_WINDOW);
    assert_eq!(state_of(&devices(&adapter).await), Some(DeviceObservedState::Started));
    assert_eq!(lockdown.reads(), 2);
    adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn developer_mode_off_is_read_again_after_the_retry_window() {
    let server = FakeUsbMuxd::new(&[(1, PHONE)]);
    let off = IosLockdownValues { developer_mode_enabled: Some(false), ..ready_values() };
    let lockdown = FakeLockdown::new(Ok(off));
    let clock = clock();
    let adapter = adapter(&server, lockdown.clone(), clock.clone(), |_| {});

    let disabled = devices(&adapter).await;
    assert_eq!(disabled[0].observed_state, DeviceObservedState::Unavailable);
    assert_eq!(
        disabled[0].diagnostic.as_ref().map(|diagnostic| diagnostic.code.as_str()),
        Some(PhysicalDeviceDiagnostic::DeveloperModeDisabled.as_str())
    );
    devices(&adapter).await;
    assert_eq!(lockdown.reads(), 1);

    lockdown.answer(Ok(ready_values()));
    clock.advance_by(AFTER_RETRY_WINDOW);
    assert_eq!(state_of(&devices(&adapter).await), Some(DeviceObservedState::Started));
    assert_eq!(lockdown.reads(), 2);
    adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn the_adapter_never_starts_or_stops_a_physical_device() {
    let server = FakeUsbMuxd::new(&[(1, PHONE)]);
    let adapter = adapter(&server, FakeLockdown::new(Err(untrusted())), clock(), |_| {});
    assert!(adapter.start_device(&phone_id()).await.is_err());
    assert!(adapter.stop_device(&phone_id()).await.is_err());
    adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn a_device_that_is_not_there_is_not_found() {
    let server = FakeUsbMuxd::new(&[]);
    let adapter = adapter(&server, FakeLockdown::new(Ok(ready_values())), clock(), |_| {});
    assert!(adapter.resolve_device(&phone_id()).await.is_err());
    adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn the_catalog_signals_an_attach_without_any_lockdown_read() {
    let server = FakeUsbMuxd::new(&[]);
    let lockdown = FakeLockdown::new(Ok(ready_values()));
    let adapter = adapter(&server, lockdown.clone(), clock(), |_| {});
    devices(&adapter).await;
    let mut changes = adapter.catalog_changes();
    server.attach(1, PHONE);
    assert!(tokio::time::timeout(Duration::from_secs(5), changes.next()).await.expect("no signal").is_some());
    assert_eq!(lockdown.reads(), 0);
    adapter.shutdown_adapter().await;
}
