//! The Doctor's checks and the Wi-Fi loss explanation.

use std::collections::HashMap;
use std::sync::Arc;
use std::time::{Duration, Instant};

use async_trait::async_trait;
use futures_util::future::FutureExt;
use trail_base::{TrailError, TrailErrorCode};
use trail_device::{DeviceTransport, DiagnosticField, ReadinessCheck, ReadinessCheckStatus};

use crate::device_registry::IosPresentDevice;
use crate::lockdown::{
    IosDdiStatus, IosDdiStatusReading, IosLockdownFailure, IosLockdownReading, IosLockdownValues, IosWirelessState,
};
use crate::network_discovery::IosLocalNetworkAccess;
use crate::network_loss_explanation::IosNetworkLossExplanation;
use crate::readiness_checks::{IosDeviceReadinessChecks, IosDeviceReadings, IosLibraryAbi, IosUsbMuxdProbe};

const PHONE: &str = "00008130-AAAA";
const OTHER: &str = "00008130-BBBB";

fn values() -> IosLockdownValues {
    IosLockdownValues {
        device_name: Some("Test iPhone".to_owned()),
        product_type: Some("iPhone18,1".to_owned()),
        product_version: Some("27.0".to_owned()),
        password_protected: Some(true),
        developer_mode_enabled: Some(true),
        ..IosLockdownValues::default()
    }
}

fn version(version: Option<&str>) -> IosLockdownValues {
    IosLockdownValues { product_version: version.map(str::to_owned), ..values() }
}

fn developer_mode(enabled: Option<bool>) -> IosLockdownValues {
    IosLockdownValues { developer_mode_enabled: enabled, ..values() }
}

fn failure(message: &str) -> IosLockdownFailure {
    IosLockdownFailure::Other(message.to_owned())
}

type Ddi = Option<Result<IosDdiStatus, IosLockdownFailure>>;
type Wireless = Option<Result<IosWirelessState, IosLockdownFailure>>;

const MOUNTED: IosDdiStatus = IosDdiStatus { mounted: true, developer_mode_enabled: Some(true) };

fn checks_on(
    lockdown: Result<IosLockdownValues, IosLockdownFailure>,
    ddi: Ddi,
    wireless: Wireless,
    transports: &[DeviceTransport],
) -> HashMap<String, ReadinessCheck> {
    let device = IosPresentDevice::new("u", transports.to_vec(), 1, None);
    let has_wireless_reader = wireless.is_some();
    let readings = IosDeviceReadings { lockdown, ddi, has_ddi_reader: true, wireless, has_wireless_reader };
    let list = IosDeviceReadinessChecks::checks(&device, &readings).unwrap();
    list.into_iter().map(|check| (check.code.clone(), check)).collect()
}

fn checks(lockdown: IosLockdownValues) -> HashMap<String, ReadinessCheck> {
    checks_on(Ok(lockdown), Some(Ok(MOUNTED)), None, &[DeviceTransport::Usb])
}

fn status(checks: &HashMap<String, ReadinessCheck>, code: &str) -> Option<ReadinessCheckStatus> {
    checks.get(code).map(|check| check.status)
}

fn diagnostic_code<'a>(checks: &'a HashMap<String, ReadinessCheck>, code: &str) -> Option<&'a str> {
    Some(checks.get(code)?.diagnostic.as_ref()?.code.as_str())
}

#[test]
fn a_ready_iphone_passes_every_check() {
    let checks = checks_on(
        Ok(values()),
        Some(Ok(MOUNTED)),
        Some(Ok(IosWirelessState { connections_enabled: Some(true) })),
        &[DeviceTransport::Usb, DeviceTransport::Network],
    );
    assert!(checks.values().all(|check| check.status == ReadinessCheckStatus::Passed));
    let mut codes: Vec<&str> = checks.keys().map(String::as_str).collect();
    codes.sort_unstable();
    assert_eq!(
        codes,
        ["developer_disk_image", "developer_mode", "os_version", "pairing", "transport", "wifi_connections"]
    );
}

#[test]
fn untrusted_lockdown_blocks_pairing_and_guesses_nothing_else() {
    let untrusted = IosLockdownFailure::Untrusted("no record".to_owned());
    let checks = checks_on(Err(untrusted), None, None, &[DeviceTransport::Usb]);
    assert_eq!(status(&checks, "pairing"), Some(ReadinessCheckStatus::Blocked));
    assert_eq!(diagnostic_code(&checks, "pairing"), Some("device_untrusted"));
    assert_eq!(status(&checks, "os_version"), None);
    assert_eq!(status(&checks, "transport"), Some(ReadinessCheckStatus::Passed));
}

#[test]
fn a_locked_device_needs_attention_and_pairing_is_unknown() {
    let locked = IosLockdownFailure::Locked("locked".to_owned());
    let checks = checks_on(Err(locked), None, None, &[DeviceTransport::Usb]);
    assert_eq!(status(&checks, "lock"), Some(ReadinessCheckStatus::Attention));
    assert_eq!(diagnostic_code(&checks, "lock"), Some("requires_unlock"));
    assert_eq!(status(&checks, "pairing"), Some(ReadinessCheckStatus::Unknown));
}

#[test]
fn an_unreadable_lockdown_is_unknown() {
    let checks = checks_on(Err(failure("boom")), None, None, &[DeviceTransport::Usb]);
    assert_eq!(status(&checks, "pairing"), Some(ReadinessCheckStatus::Unknown));
}

#[test]
fn an_old_os_is_blocked_and_an_unreported_version_unknown() {
    let old = checks(version(Some("16.7")));
    assert_eq!(status(&old, "os_version"), Some(ReadinessCheckStatus::Blocked));
    assert_eq!(diagnostic_code(&old, "os_version"), Some("os_version_unsupported"));
    for supported in ["26.7.3", "27.0.1"] {
        assert_eq!(status(&checks(version(Some(supported))), "os_version"), Some(ReadinessCheckStatus::Passed));
    }
    assert_eq!(status(&checks(version(None)), "os_version"), Some(ReadinessCheckStatus::Unknown));
}

#[test]
fn developer_mode_off_is_blocked_and_unreported_falls_back_to_the_mounter() {
    let mode = |checks: HashMap<String, ReadinessCheck>| status(&checks, "developer_mode");
    assert_eq!(mode(checks(developer_mode(Some(false)))), Some(ReadinessCheckStatus::Blocked));
    assert_eq!(mode(checks(developer_mode(None))), Some(ReadinessCheckStatus::Passed));
    let without_mounter = checks_on(Ok(developer_mode(None)), None, None, &[DeviceTransport::Usb]);
    assert_eq!(mode(without_mounter), Some(ReadinessCheckStatus::Unknown));
}

#[test]
fn developer_mode_off_names_the_setting_and_does_not_point_at_xcode() {
    let unmounted = IosDdiStatus { mounted: false, developer_mode_enabled: Some(false) };
    let checks = checks_on(Ok(developer_mode(Some(false))), Some(Ok(unmounted)), None, &[DeviceTransport::Usb]);
    let mode = checks["developer_mode"].diagnostic.as_ref().unwrap();
    assert_eq!(mode.code, "developer_mode_disabled");
    assert!(mode.message.contains("Settings › Privacy & Security › Developer Mode"));
    let image = &checks["developer_disk_image"];
    assert_eq!(image.status, ReadinessCheckStatus::Unknown);
    let image = image.diagnostic.as_ref().unwrap();
    assert_ne!(image.code, "ddi_missing");
    assert!(!image.message.contains("Xcode"));
}

#[test]
fn an_unmounted_image_offers_explicit_preparation_and_a_failed_read_is_unknown() {
    let unmounted = IosDdiStatus { mounted: false, developer_mode_enabled: Some(true) };
    let missing = checks_on(Ok(values()), Some(Ok(unmounted)), None, &[DeviceTransport::Usb]);
    assert_eq!(status(&missing, "developer_disk_image"), Some(ReadinessCheckStatus::Blocked));
    assert_eq!(diagnostic_code(&missing, "developer_disk_image"), Some("ddi_missing"));
    let hint = &missing["developer_disk_image"].diagnostic.as_ref().unwrap().message;
    assert!(hint.contains("Xcode"));
    assert!(hint.contains("trail devices prepare <device> --confirm"));
    let failed = checks_on(Ok(values()), Some(Err(failure("x"))), None, &[DeviceTransport::Usb]);
    assert_eq!(status(&failed, "developer_disk_image"), Some(ReadinessCheckStatus::Unknown));
}

#[test]
fn wifi_connections_off_is_attention_and_a_failed_read_unknown() {
    let wifi = |wireless: Wireless| {
        status(&checks_on(Ok(values()), Some(Ok(MOUNTED)), wireless, &[DeviceTransport::Usb]), "wifi_connections")
    };
    let off = IosWirelessState { connections_enabled: Some(false) };
    assert_eq!(wifi(Some(Ok(off))), Some(ReadinessCheckStatus::Attention));
    assert_eq!(wifi(Some(Err(failure("x")))), Some(ReadinessCheckStatus::Unknown));
    assert_eq!(wifi(None), None);
}

#[test]
fn the_transport_check_reports_usb_and_network_routes() {
    let check = IosDeviceReadinessChecks::transport_check(&[DeviceTransport::Network]).unwrap();
    assert_eq!(check.status, ReadinessCheckStatus::Passed);
    let fields = check.diagnostic.unwrap().fields;
    assert_eq!(fields, [DiagnosticField::new("usb", "false"), DiagnosticField::new("network", "true")]);
    assert_eq!(IosDeviceReadinessChecks::transport_check(&[]).unwrap().status, ReadinessCheckStatus::Blocked);
}

#[test]
fn the_library_check_compares_the_linked_abi_with_the_expected_one() {
    let status =
        |linked| IosDeviceReadinessChecks::library_check(IosLibraryAbi { linked, expected: 14 }).unwrap().status;
    assert_eq!(status(14), ReadinessCheckStatus::Passed);
    assert_eq!(status(13), ReadinessCheckStatus::Blocked);
}

/// Answers `values` named "Fast iPhone"; `slow` never answers in time.
struct StubLockdown {
    slow: Option<&'static str>,
}

#[async_trait]
impl IosLockdownReading for StubLockdown {
    async fn read_values(
        &self,
        udid: &str,
        _transport: DeviceTransport,
    ) -> Result<IosLockdownValues, IosLockdownFailure> {
        if self.slow == Some(udid) {
            tokio::time::sleep(Duration::from_secs(30)).await;
        }
        Ok(IosLockdownValues { device_name: Some("Fast iPhone".to_owned()), ..values() })
    }
}

struct StubDdi;

#[async_trait]
impl IosDdiStatusReading for StubDdi {
    async fn read_status(&self, _: &str, _: DeviceTransport) -> Result<IosDdiStatus, IosLockdownFailure> {
        Ok(MOUNTED)
    }
}

fn probe_answering() -> IosUsbMuxdProbe {
    Arc::new(|| async { Ok(1) }.boxed())
}

fn doctor(probe: IosUsbMuxdProbe) -> IosDeviceReadinessChecks {
    IosDeviceReadinessChecks::new(probe, Arc::new(StubLockdown { slow: None }))
}

#[tokio::test]
async fn usbmuxd_answering_passes_and_failing_or_hanging_is_blocked() {
    let ok = doctor(probe_answering()).library_abi(Arc::new(|| IosLibraryAbi { linked: 14, expected: 14 }));
    let checks = ok.host_checks().await.unwrap();
    let codes: Vec<&str> = checks.iter().map(|check| check.code.as_str()).collect();
    assert_eq!(codes, ["usbmuxd", "idevice_library"]);
    assert!(checks.iter().all(|check| check.status == ReadinessCheckStatus::Passed));

    let down =
        doctor(Arc::new(|| async { Err(TrailError::new(TrailErrorCode::HostTransportUnavailable, "gone")) }.boxed()));
    assert_eq!(down.host_checks().await.unwrap()[0].status, ReadinessCheckStatus::Blocked);

    let hung = doctor(Arc::new(|| {
        async {
            tokio::time::sleep(Duration::from_secs(30)).await;
            Ok(0)
        }
        .boxed()
    }))
    .timeout(Duration::from_millis(50));
    assert_eq!(hung.host_checks().await.unwrap()[0].status, ReadinessCheckStatus::Blocked);
}

#[tokio::test]
async fn a_slow_device_times_out_without_holding_back_the_other() {
    let doctor = IosDeviceReadinessChecks::new(probe_answering(), Arc::new(StubLockdown { slow: Some(OTHER) }))
        .ddi_status(Arc::new(StubDdi))
        .timeout(Duration::from_millis(100));
    let devices = [
        IosPresentDevice::new(PHONE, vec![DeviceTransport::Usb, DeviceTransport::Network], 1, None),
        IosPresentDevice::new(OTHER, vec![DeviceTransport::Network], 2, None),
    ];
    let start = Instant::now();
    let result = doctor.run(&devices).await.unwrap();
    assert!(start.elapsed() < Duration::from_secs(5));
    let ids: Vec<&str> = result.iter().map(|device| device.device_id.native_identifier()).collect();
    assert_eq!(ids, [PHONE, OTHER]);
    let status = |index: usize, code: &str| {
        result[index].checks.iter().find(|check| check.code == code).map(|check| check.status)
    };
    assert_eq!(result[0].name, "Fast iPhone");
    assert_eq!(status(0, "pairing"), Some(ReadinessCheckStatus::Passed));
    assert_eq!(result[1].name, OTHER);
    assert_eq!(status(1, "pairing"), Some(ReadinessCheckStatus::Unknown));
    assert_eq!(status(1, "transport"), Some(ReadinessCheckStatus::Passed));
}

#[test]
fn each_loss_reason_maps_to_its_sentence_under_device_disconnected() {
    let refused = if cfg!(target_os = "macos") { "refused this Mac's" } else { "refused this computer's" };
    let expected = [
        ("refused", refused),
        ("refused", "heartbeat; reconnect it by cable once"),
        ("timeout", "stopped answering on Wi-Fi"),
        ("sleepy", "is asleep"),
        ("unresolved", "address did not resolve"),
        ("connection", "dropped"),
        ("endpoint", "address could not be used"),
        ("open", "could not open a Wi-Fi connection"),
        ("unreachable", "is not reachable on this network"),
    ];
    for (reason, fragment) in expected {
        let diagnostic =
            IosNetworkLossExplanation::diagnostic(Some(reason), Some(IosLocalNetworkAccess::Available)).unwrap();
        assert_eq!(diagnostic.code, "device_disconnected");
        assert!(diagnostic.message.contains(fragment), "{reason}");
        assert_eq!(diagnostic.fields, [DiagnosticField::new("networkLoss", reason)]);
    }
    assert_eq!(IosNetworkLossExplanation::sentence("something-new"), "The iPhone is not reachable on Wi-Fi.");
}

#[test]
fn there_is_nothing_to_say_without_a_loss_and_with_the_permission_fine_or_unknown() {
    for access in [Some(IosLocalNetworkAccess::Available), Some(IosLocalNetworkAccess::Unknown), None] {
        assert_eq!(IosNetworkLossExplanation::diagnostic(None, access), None);
    }
}

#[test]
fn a_denied_local_network_wins_over_the_loss_reason() {
    let diagnostic =
        IosNetworkLossExplanation::diagnostic(Some("timeout"), Some(IosLocalNetworkAccess::Denied)).unwrap();
    assert_eq!(diagnostic.code, "local_network_denied");
    assert!(diagnostic.message.contains("System Settings › Privacy & Security › Local Network"));
    assert!(!diagnostic.message.contains("sudo"));
    let keys: Vec<&str> = diagnostic.fields.iter().map(|field| field.key.as_str()).collect();
    assert_eq!(keys, ["localNetworkAccess", "networkLoss"]);
}

#[test]
fn the_local_network_check_follows_the_access() {
    let check = |access| IosNetworkLossExplanation::local_network_check(access).unwrap();
    assert_eq!(check(None), None);
    assert_eq!(check(Some(IosLocalNetworkAccess::Available)).unwrap().status, ReadinessCheckStatus::Passed);
    assert_eq!(check(Some(IosLocalNetworkAccess::Unknown)).unwrap().status, ReadinessCheckStatus::Unknown);
    let denied = check(Some(IosLocalNetworkAccess::Denied)).unwrap();
    assert_eq!(denied.code, "local_network");
    assert_eq!(denied.status, ReadinessCheckStatus::Attention);
    let diagnostic = denied.diagnostic.unwrap();
    assert_eq!(diagnostic.code, "local_network_denied");
    assert!(diagnostic.message.contains("Local Network"));
}

#[tokio::test]
async fn host_checks_include_local_network_only_with_the_direct_path() {
    let with_access = doctor(probe_answering()).local_network_access(Arc::new(|| Some(IosLocalNetworkAccess::Denied)));
    let checks = with_access.host_checks().await.unwrap();
    let codes: Vec<&str> = checks.iter().map(|check| check.code.as_str()).collect();
    assert_eq!(codes, ["usbmuxd", "local_network"]);
    assert_eq!(checks[1].status, ReadinessCheckStatus::Attention);

    let without = doctor(probe_answering()).host_checks().await.unwrap();
    assert_eq!(without.len(), 1);
    assert_eq!(without[0].code, "usbmuxd");
}

#[tokio::test]
async fn on_windows_each_missing_part_says_its_own_fix() {
    use crate::IosUsbService::{Missing, Running, Stopped};
    let silent: IosUsbMuxdProbe =
        Arc::new(|| async { Err(TrailError::new(TrailErrorCode::HostTransportUnavailable, "gone")) }.boxed());
    // Whether usbmuxd answers, the service, a phone without Apple's driver, and what is said.
    let cases: [(bool, Option<crate::IosUsbService>, bool, &[&str]); 8] = [
        (true, Some(Running), false, &[]),
        (true, Some(Running), true, &["apple_usb_driver_missing"]),
        (false, Some(Missing), false, &["apple_usb_service_missing"]),
        // They come from different places.
        (false, Some(Missing), true, &["apple_usb_service_missing", "apple_usb_driver_missing"]),
        (false, Some(Stopped), false, &["apple_usb_service_stopped"]),
        (false, Some(Stopped), true, &["apple_usb_service_stopped", "apple_usb_driver_missing"]),
        (false, Some(Running), false, &["usbmuxd_unavailable"]),
        (false, None, false, &["usbmuxd_unavailable"]),
    ];
    for (answers, service, device_without_driver, expected) in cases {
        let probe = if answers { probe_answering() } else { silent.clone() };
        let support = crate::IosWindowsUsbSupport { service, device_driver: Some(!device_without_driver) };
        let checks = doctor(probe).windows_usb_support(Arc::new(move || support)).host_checks().await.unwrap();
        let said: Vec<&str> =
            checks.iter().filter_map(|check| check.diagnostic.as_ref()).map(|found| found.code.as_str()).collect();
        assert_eq!(said, expected, "{answers} {support:?}");
    }
}
