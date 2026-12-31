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
    // Regression test for https://github.com/ailtonvivaz/trail/issues/106
    let server = FakeUsbMuxd::new(&[(1, PHONE)]);
    let lockdown = FakeLockdown::new(Ok(ready_values()));
    let adapter = adapter(&server, lockdown.clone(), clock(), |_| {});

    let first = devices(&adapter).await;
    let second = devices(&adapter).await;
    let ids: Vec<&str> = first.iter().map(|device| device.device_id.as_str()).collect();
    assert_eq!(ids, [format!("ios-device:{PHONE}")]);
    assert_eq!(first, second);
    assert_eq!(adapter.resolve_device(&phone_id()).await.unwrap(), first[0]);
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

#[tokio::test]
async fn physical_restart_waits_for_a_new_boot_and_sends_one_request() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    use trail_device::DeviceTransport;
    use trail_ios_device_link::IosDeviceRestarting;

    struct Relay(AtomicUsize);
    #[async_trait::async_trait]
    impl IosDeviceRestarting for Relay {
        async fn restart(&self, udid: &str, transport: DeviceTransport) -> Result<(), IosLockdownFailure> {
            assert_eq!(udid, PHONE);
            assert_eq!(transport, DeviceTransport::Usb);
            self.0.fetch_add(1, Ordering::SeqCst);
            Ok(())
        }
    }
    let server = FakeUsbMuxd::new(&[(1, PHONE)]);
    let boot = |id: &str| IosLockdownValues { boot_session_id: Some(id.into()), ..ready_values() };
    let lockdown = FakeLockdown::new(Ok(boot("first")));
    let relay = Arc::new(Relay(AtomicUsize::new(0)));
    let adapter = adapter(&server, lockdown.clone(), clock(), |parts| parts.restarter = Some(relay.clone()));
    let target = phone_id();
    adapter.check_restart(&target).unwrap();
    let request = adapter.restart_device(&target);
    tokio::pin!(request);
    let replug = async {
        while lockdown.reads() < 2 || server.listener_count() == 0 {
            tokio::task::yield_now().await;
        }
        server.detach(1);
        wait_for(&adapter, |devices| devices.is_empty()).await;
        server.attach(2, PHONE);
        wait_for(&adapter, |devices| state_of(devices) == Some(DeviceObservedState::Started)).await;
        server.detach(2);
        wait_for(&adapter, |devices| devices.is_empty()).await;
        lockdown.answer(Err(IosLockdownFailure::Locked("locked".into())));
        server.attach(3, PHONE);
        wait_for(&adapter, |devices| state_of(devices) == Some(DeviceObservedState::Unavailable)).await;
    };
    tokio::select! {
        result = &mut request => panic!("the phone has not returned yet: {result:?}"),
        () = replug => {}
        () = tokio::time::sleep(Duration::from_secs(6)) => panic!("no restart request"),
    }
    lockdown.answer(Ok(boot("second")));
    server.pair(3);
    let result = tokio::time::timeout(Duration::from_secs(4), request).await.unwrap().unwrap();
    assert_eq!(result.device.boot_identity.as_deref(), Some("second"));
    assert!(!result.was_stopped);
    assert_eq!(relay.0.load(Ordering::SeqCst), 1);
    adapter.shutdown_adapter().await;
}

#[derive(Default)]
struct Image {
    mounted: std::sync::atomic::AtomicBool,
    mounts: std::sync::Mutex<Vec<String>>,
    stays_missing: bool,
}

#[async_trait::async_trait]
impl crate::IosDevicePreparing for Image {
    async fn check_available(&self) -> trail_base::TrailResult<()> {
        Ok(())
    }

    async fn mount(&self, udid: &str) -> trail_base::TrailResult<()> {
        self.mounts.lock().unwrap().push(udid.to_owned());
        self.mounted.store(!self.stays_missing, std::sync::atomic::Ordering::SeqCst);
        Ok(())
    }
}

#[async_trait::async_trait]
impl trail_ios_device_link::IosDdiStatusReading for Image {
    async fn read_status(
        &self,
        _: &str,
        _: trail_device::DeviceTransport,
    ) -> Result<trail_ios_device_link::IosDdiStatus, IosLockdownFailure> {
        Ok(trail_ios_device_link::IosDdiStatus {
            mounted: self.mounted.load(std::sync::atomic::Ordering::SeqCst),
            developer_mode_enabled: None,
        })
    }
}

#[tokio::test]
async fn prepare_device_never_mounts_on_discovery_and_checks_the_result_before_success() {
    for stays_missing in [false, true] {
        let server = FakeUsbMuxd::new(&[(1, PHONE)]);
        let image = Arc::new(Image { stays_missing, ..Image::default() });
        let adapter = adapter(&server, FakeLockdown::new(Ok(ready_values())), clock(), |parts| {
            parts.preparation = Some(image.clone());
            parts.ddi_status = Some(image.clone());
        });
        devices(&adapter).await;
        adapter.check_preparation(&phone_id()).await.unwrap();
        assert!(image.mounts.lock().unwrap().is_empty());
        let result = adapter.prepare_device(&phone_id()).await;
        if stays_missing {
            assert_eq!(result.unwrap_err().detail_value("reason"), Some("ddi_mount_failed"));
        } else {
            result.unwrap();
            adapter.prepare_device(&phone_id()).await.unwrap();
        }
        assert_eq!(*image.mounts.lock().unwrap(), [PHONE]);
        adapter.shutdown_adapter().await;
    }
}

#[tokio::test]
async fn prepare_device_cannot_assume_an_unreadable_image_is_missing() {
    let server = FakeUsbMuxd::new(&[(1, PHONE)]);
    let image = Arc::new(Image::default());
    let adapter = adapter(&server, FakeLockdown::new(Ok(ready_values())), clock(), |parts| {
        parts.preparation = Some(image.clone());
        parts.ddi_status = None;
    });
    let error = adapter.check_preparation(&phone_id()).await.unwrap_err();
    assert_eq!(error.detail_value("reason"), Some("ddi_status_unreadable"));
    assert!(image.mounts.lock().unwrap().is_empty());
    adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn prepare_device_requires_pairing_and_developer_mode() {
    let server = FakeUsbMuxd::new(&[(1, PHONE)]);
    let image = Arc::new(Image::default());
    let lockdown = FakeLockdown::new(Err(untrusted()));
    let adapter = adapter(&server, lockdown.clone(), clock(), |parts| {
        parts.preparation = Some(image.clone());
        parts.ddi_status = Some(image.clone());
    });
    for (answer, reason) in [
        (Err(untrusted()), "device_untrusted"),
        (Err(IosLockdownFailure::Locked("locked".into())), "requires_unlock"),
        (Ok(IosLockdownValues { developer_mode_enabled: Some(false), ..ready_values() }), "developer_mode_disabled"),
        (Ok(IosLockdownValues { developer_mode_enabled: None, ..ready_values() }), "ddi_prerequisites_unknown"),
    ] {
        lockdown.answer(answer);
        assert_eq!(adapter.check_preparation(&phone_id()).await.unwrap_err().detail_value("reason"), Some(reason));
    }
    assert!(image.mounts.lock().unwrap().is_empty());
    adapter.shutdown_adapter().await;
}

#[test]
fn cmio_sound_controls_apply_only_to_usb_screens_up_to_ios_26() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/109
    use trail_device::{DeviceDescriptorInit, DeviceTransport, PhysicalDeviceConnection};
    for (runtime, transport, routed) in [
        ("iOS 26.5", DeviceTransport::Usb, true),
        ("iOS 18.4", DeviceTransport::Usb, true),
        ("iOS 26.5", DeviceTransport::Network, false),
        ("iOS 27.0", DeviceTransport::Usb, false),
        ("iOS", DeviceTransport::Usb, false),
    ] {
        let mut init = DeviceDescriptorInit::new(phone_id(), "Phone", runtime, DeviceObservedState::Started, 0);
        init.physical_connection =
            Some(PhysicalDeviceConnection::new([transport], transport, "iPhone18,1", None, None).unwrap());
        init.boot_identity = Some("boot".into());
        let device = DeviceDescriptor::new(init).unwrap();
        assert_eq!(IosDeviceAdapter::routes_sound_to_host(&device), routed, "{runtime} {transport:?}");
    }
}
