use trail_base::{DeviceEnvironment, DevicePlatform};
use trail_device::{DeviceDescriptor, DeviceObservedState, DeviceTransport, PhysicalDeviceDiagnostic};

use crate::descriptor_mapper::{IosDeviceDescriptorMapper, IosLockdownOutcome};
use crate::device_registry::IosPresentDevice;
use crate::lockdown::{IosDdiStatus, IosDdiStatusJson, IosLockdownFailure, IosLockdownJson, IosLockdownValues};

const UDID: &str = "00008130-001A2B3C4D5E6F78";

fn values() -> IosLockdownValues {
    IosLockdownValues {
        device_name: Some("Ada's iPhone".to_owned()),
        product_type: Some("iPhone18,1".to_owned()),
        product_version: Some("27.0.1".to_owned()),
        password_protected: Some(true),
        developer_mode_enabled: Some(true),
        ..IosLockdownValues::default()
    }
}

fn version(version: &str) -> IosLockdownValues {
    IosLockdownValues { product_version: Some(version.to_owned()), ..values() }
}

fn present(transports: &[DeviceTransport]) -> IosPresentDevice {
    IosPresentDevice::new(UDID, transports.to_vec(), 1, None)
}

fn map_on(outcome: &IosLockdownOutcome, transports: &[DeviceTransport], slow_link: bool) -> DeviceDescriptor {
    IosDeviceDescriptorMapper::descriptor(&present(transports), outcome, None, slow_link, false, 42).unwrap()
}

fn map(outcome: &IosLockdownOutcome) -> DeviceDescriptor {
    map_on(outcome, &[DeviceTransport::Usb], false)
}

fn map_values(values: IosLockdownValues) -> DeviceDescriptor {
    map(&IosLockdownOutcome::Values(values))
}

fn code(descriptor: &DeviceDescriptor) -> Option<&str> {
    descriptor.diagnostic.as_ref().map(|diagnostic| diagnostic.code.as_str())
}

#[test]
fn the_model_is_named_from_the_product_type() {
    let descriptor = map_values(IosLockdownValues { product_type: Some("iPhone16,1".to_owned()), ..values() });
    assert_eq!(descriptor.hardware_model.as_deref(), Some("iPhone16,1"));
    assert_eq!(descriptor.model_name.as_deref(), Some("iPhone 15 Pro"));
    assert_eq!(map(&IosLockdownOutcome::Untrusted).model_name, None);
    // Every iPhone is Apple's, read or not.
    assert_eq!(descriptor.manufacturer.as_deref(), Some("Apple"));
    assert_eq!(map(&IosLockdownOutcome::Untrusted).manufacturer.as_deref(), Some("Apple"));
}

#[test]
fn a_slow_link_keeps_the_device_started_and_says_so() {
    let descriptor = map_on(&IosLockdownOutcome::Values(values()), &[DeviceTransport::Usb], true);
    assert_eq!(descriptor.observed_state, DeviceObservedState::Started);
    assert_eq!(code(&descriptor), Some("slow_link"));
    // Another diagnostic is not overwritten.
    let locked = map_on(&IosLockdownOutcome::Locked, &[DeviceTransport::Usb], true);
    assert_eq!(code(&locked), Some(PhysicalDeviceDiagnostic::RequiresUnlock.as_str()));
}

#[test]
fn a_paired_phone_with_developer_mode_is_a_started_physical_ios_device() {
    let descriptor = map_values(values());
    assert_eq!(descriptor.device_id.as_str(), format!("ios-device:{UDID}"));
    assert_eq!(descriptor.platform, DevicePlatform::Ios);
    assert_eq!(descriptor.environment, DeviceEnvironment::Physical);
    assert_eq!(descriptor.name, "Ada's iPhone");
    assert_eq!(descriptor.runtime, "iOS 27.0.1");
    assert_eq!(descriptor.hardware_model.as_deref(), Some("iPhone18,1"));
    assert_eq!(descriptor.observed_state, DeviceObservedState::Started);
    assert_eq!(descriptor.diagnostic, None);
    let connection = descriptor.physical_connection.unwrap();
    assert_eq!(connection.transports, [DeviceTransport::Usb]);
    assert_eq!(connection.hardware_model, "iPhone18,1");
}

#[test]
fn the_boot_identity_is_the_boot_session_else_the_attach_generation() {
    let session =
        |id: &str| map_values(IosLockdownValues { boot_session_id: Some(id.to_owned()), ..values() }).boot_identity;
    assert_eq!(session("BD8DDF20-AAAA").as_deref(), Some("BD8DDF20-AAAA"));
    assert_eq!(session("58ADB565-BBBB").as_deref(), Some("58ADB565-BBBB"));
    assert_eq!(map_values(values()).boot_identity.as_deref(), Some("usbmuxd-attach-1"));
    assert_eq!(session("").as_deref(), Some("usbmuxd-attach-1"));
}

#[test]
fn unknown_developer_mode_is_not_a_diagnostic() {
    let descriptor = map_values(IosLockdownValues { developer_mode_enabled: None, ..values() });
    assert_eq!(descriptor.observed_state, DeviceObservedState::Started);
}

#[test]
fn untrusted_and_locked_phones_are_unavailable() {
    let untrusted = map(&IosLockdownOutcome::Untrusted);
    assert_eq!(untrusted.observed_state, DeviceObservedState::Unavailable);
    assert_eq!(code(&untrusted), Some(PhysicalDeviceDiagnostic::DeviceUntrusted.as_str()));
    assert_eq!(untrusted.name, UDID);
    let locked = map(&IosLockdownOutcome::Locked);
    assert_eq!(locked.observed_state, DeviceObservedState::Unavailable);
    assert_eq!(code(&locked), Some(PhysicalDeviceDiagnostic::RequiresUnlock.as_str()));
}

#[test]
fn developer_mode_off_is_developer_mode_disabled() {
    let descriptor = map_values(IosLockdownValues { developer_mode_enabled: Some(false), ..values() });
    assert_eq!(descriptor.observed_state, DeviceObservedState::Unavailable);
    assert_eq!(code(&descriptor), Some(PhysicalDeviceDiagnostic::DeveloperModeDisabled.as_str()));
}

#[test]
fn an_old_os_is_unsupported_and_wins_over_developer_mode() {
    let descriptor = map_values(IosLockdownValues { developer_mode_enabled: Some(false), ..version("16.7") });
    assert_eq!(descriptor.observed_state, DeviceObservedState::Unavailable);
    assert_eq!(code(&descriptor), Some(PhysicalDeviceDiagnostic::OsVersionUnsupported.as_str()));
    assert_eq!(descriptor.runtime, "iOS 16.7");
    assert_eq!(map_values(version("26.7.3")).observed_state, DeviceObservedState::Started);
    assert_eq!(map_values(version("27.0")).observed_state, DeviceObservedState::Started);
}

#[test]
fn the_name_falls_back_to_the_model_then_the_udid() {
    assert_eq!(map_values(IosLockdownValues { device_name: None, ..values() }).name, "iPhone18,1");
    let bare = IosLockdownValues { device_name: Some(String::new()), product_type: None, ..values() };
    assert_eq!(map_values(bare).name, UDID);
}

#[test]
fn an_unreadable_lockdown_is_unknown_with_the_cause() {
    let descriptor = map(&IosLockdownOutcome::Unreadable("timed out".to_owned()));
    assert_eq!(descriptor.observed_state, DeviceObservedState::Unknown);
    assert_eq!(code(&descriptor), Some(IosDeviceDescriptorMapper::LOCKDOWN_UNREADABLE_CODE));
    assert_eq!(descriptor.diagnostic.as_ref().unwrap().fields[0].value, "timed out");
    assert_eq!(descriptor.physical_connection.unwrap().hardware_model, "unknown");
    assert_eq!(descriptor.hardware_model, None);
}

#[test]
fn usb_is_preferred_and_network_alone_is_the_active_transport() {
    let outcome = IosLockdownOutcome::Values(values());
    let both = map_on(&outcome, &[DeviceTransport::Network, DeviceTransport::Usb], false);
    let connection = both.physical_connection.unwrap();
    assert_eq!(connection.transports, [DeviceTransport::Usb, DeviceTransport::Network]);
    assert_eq!(connection.active_transport, DeviceTransport::Usb);
    let wifi = map_on(&outcome, &[DeviceTransport::Network], false);
    assert_eq!(wifi.physical_connection.unwrap().active_transport, DeviceTransport::Network);
}

#[test]
fn the_lockdown_json_decodes_values_and_failure_kinds() {
    let ok = br#"{"ok":true,"values":{"DeviceName":"X","ProductType":"iPhone18,1","ProductVersion":"27.0",
        "PasswordProtected":true,"DeveloperModeStatus":null},"error":null}"#;
    let values = IosLockdownJson::decode(ok).unwrap();
    assert_eq!(values.device_name.as_deref(), Some("X"));
    assert_eq!(values.password_protected, Some(true));
    assert_eq!(values.developer_mode_enabled, None);

    let failure = |kind: &str| {
        let json = format!(r#"{{"ok":false,"values":null,"error":{{"kind":"{kind}","message":"m"}}}}"#);
        IosLockdownJson::decode(json.as_bytes()).unwrap_err()
    };
    let message = || "m".to_owned();
    assert_eq!(failure("untrusted"), IosLockdownFailure::Untrusted(message()));
    assert_eq!(failure("locked"), IosLockdownFailure::Locked(message()));
    assert_eq!(failure("not_found"), IosLockdownFailure::NotFound(message()));
    assert_eq!(failure("other"), IosLockdownFailure::Other(message()));
    assert!(IosLockdownJson::decode(b"nope").is_err());
}

#[test]
fn the_lockdown_json_carries_the_boot_session_language_and_locale() {
    let full = br#"{"ok":true,"values":{"DeviceName":"X","ProductType":"iPhone18,1","ProductVersion":"27.0",
        "PasswordProtected":true,"DeveloperModeStatus":true,"BootSessionID":"AB-1","Language":"pt-BR",
        "Locale":"pt_BR"},"error":null}"#;
    let values = IosLockdownJson::decode(full).unwrap();
    assert_eq!(values.boot_session_id.as_deref(), Some("AB-1"));
    assert_eq!(values.language.as_deref(), Some("pt-BR"));
    assert_eq!(values.locale.as_deref(), Some("pt_BR"));
    let bare = br#"{"ok":true,"values":{"DeviceName":"X","ProductType":null,"ProductVersion":null,
        "PasswordProtected":null,"DeveloperModeStatus":null,"BootSessionID":null,"Language":null,
        "Locale":null},"error":null}"#;
    let none = IosLockdownJson::decode(bare).unwrap();
    assert_eq!((none.boot_session_id, none.language, none.locale), (None, None, None));
}

#[test]
fn the_ddi_status_json_decodes_status_and_failure_kinds() {
    let ok = br#"{"ok":true,"mounted":true,"developerMode":null,"error":null}"#;
    assert_eq!(IosDdiStatusJson::decode(ok), Ok(IosDdiStatus { mounted: true, developer_mode_enabled: None }));
    let off = br#"{"ok":true,"mounted":false,"developerMode":false,"error":null}"#;
    assert_eq!(IosDdiStatusJson::decode(off), Ok(IosDdiStatus { mounted: false, developer_mode_enabled: Some(false) }));
    let locked = br#"{"ok":false,"mounted":null,"developerMode":null,"error":{"kind":"locked","message":"m"}}"#;
    assert_eq!(IosDdiStatusJson::decode(locked), Err(IosLockdownFailure::Locked("m".to_owned())));
    assert!(IosDdiStatusJson::decode(b"nope").is_err());
}

#[test]
fn restart_needs_a_positive_reply_from_the_device() {
    use crate::IosRestartJson;
    assert_eq!(IosRestartJson::decode(br#"{"ok":true}"#), Ok(()));
    let locked = br#"{"ok":false,"error":{"kind":"locked","message":"locked"}}"#;
    assert!(matches!(IosRestartJson::decode(locked), Err(IosLockdownFailure::Locked(_))));
    assert!(IosRestartJson::decode(br#"{"ok":false}"#).is_err());
    assert!(IosRestartJson::decode(b"").is_err());
}
