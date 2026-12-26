use trail_base::{DeviceEnvironment, DevicePlatform};

use crate::testing::*;
use crate::{
    DeviceDescriptor, DeviceObservedState, DiagnosticField, HostReadinessEvidence, HostReadinessProbe,
    HostReadinessProbeInit, HostReadinessStatus, PhysicalDeviceReadiness, ReadinessCheck, ReadinessCheckStatus,
    SafeDiagnostic,
};

fn phone(state: DeviceObservedState) -> DeviceDescriptor {
    device(AndroidDevice, "TESTSERIAL01", "Phone", state)
}

fn discovery(namespace: DeviceNamespace, adapter: &str, devices: &[DeviceDescriptor]) -> HostReadinessProbe {
    HostReadinessProbe::discovery(adapter, namespace, devices, HostReadinessEvidence::default()).unwrap()
}

#[test]
fn a_physical_adapter_with_nothing_connected_is_blocked_with_stable_hints() {
    let probe = discovery(AndroidDevice, "android-device", &[]);
    assert_eq!(probe.status, HostReadinessStatus::Blocked);
    assert_eq!(probe.environment, DeviceEnvironment::Physical);
    let diagnostic = probe.diagnostic.unwrap();
    assert_eq!(diagnostic.code, "physical_device_none_connected");
    let hints: Vec<_> = diagnostic.fields.iter().filter(|f| f.key == "hint").map(|f| f.value.as_str()).collect();
    assert_eq!(hints, ["usb_debugging", "unlock_after_restart"]);
}

#[test]
fn an_iphone_that_is_not_there_is_not_asked_for_androids_setting() {
    let diagnostic = discovery(IosDevice, "ios-device", &[]).diagnostic.unwrap();
    assert_eq!(diagnostic.code, "physical_device_none_connected");
    assert_eq!(diagnostic.message, "No iPhone or iPad is connected by cable or over Wi-Fi.");
    let hints: Vec<_> = diagnostic.fields.iter().filter(|f| f.key == "hint").map(|f| f.value.as_str()).collect();
    assert_eq!(hints, ["unlock_after_restart"]);
}

#[test]
fn devices_listed_but_none_usable_is_not_ready() {
    let probe = discovery(AndroidDevice, "android-device", &[phone(DeviceObservedState::Unavailable)]);
    assert_eq!(probe.status, HostReadinessStatus::Blocked);
    assert_eq!(probe.diagnostic.unwrap().code, "physical_device_not_ready");
}

#[test]
fn a_virtual_adapter_keeps_the_virtual_device_wording_and_environment() {
    let probe = discovery(AndroidEmulator, "android-emulator", &[]);
    assert_eq!(probe.environment, DeviceEnvironment::Emulator);
    assert_eq!(probe.diagnostic.unwrap().code, "host_platform_has_no_devices");
    assert!(probe.host_checks.is_empty());
}

#[test]
fn per_device_readiness_is_rejected_on_a_virtual_probe() {
    let mut init =
        HostReadinessProbeInit::new("android-emulator", DevicePlatform::Android, HostReadinessStatus::Ready, 1);
    init.physical_devices = vec![PhysicalDeviceReadiness::new(id(AndroidDevice, "TESTSERIAL01"), "Phone", Vec::new())];
    assert!(HostReadinessProbe::new(init).is_err());
}

#[test]
fn a_check_that_did_not_pass_requires_a_diagnostic() {
    assert!(ReadinessCheck::new("adb_server", ReadinessCheckStatus::Blocked, None).is_err());
    assert_eq!(ReadinessCheck::passed("adb_server", None).unwrap().status, ReadinessCheckStatus::Passed);
}

#[test]
fn a_probe_without_environment_decodes_as_virtual_without_checks() {
    let json = r#"{"adapterID":"android-emulator","platform":"android","status":"ready","availableDeviceCount":1}"#;
    let probe: HostReadinessProbe = serde_json::from_str(json).unwrap();
    assert_eq!(probe.environment, DeviceEnvironment::Emulator);
    assert!(probe.host_checks.is_empty());
    assert!(probe.physical_devices.is_empty());
}

#[test]
fn host_checks_and_environment_round_trip() {
    let check = ReadinessCheck::new(
        "adb_client_match",
        ReadinessCheckStatus::Attention,
        Some(SafeDiagnostic::new(
            "adb_server_version_mismatch",
            "Two adb installs.",
            vec![DiagnosticField::new("serverVersion", "41")],
        )),
    )
    .unwrap();
    let probe = HostReadinessProbe::discovery(
        "android-device",
        AndroidDevice,
        &[phone(DeviceObservedState::Started)],
        HostReadinessEvidence { host_checks: vec![check.clone()], ..HostReadinessEvidence::default() },
    )
    .unwrap();
    let decoded: HostReadinessProbe = serde_json::from_str(&serde_json::to_string(&probe).unwrap()).unwrap();
    assert_eq!(decoded, probe);
    assert_eq!(decoded.environment, DeviceEnvironment::Physical);
    assert_eq!(decoded.host_checks, [check]);
}
