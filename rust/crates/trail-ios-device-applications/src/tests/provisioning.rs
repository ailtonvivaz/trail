use std::time::{Duration, SystemTime, UNIX_EPOCH};

use plist::{Dictionary, Value};
use trail_device::DiagnosticField;

use crate::{ProvisioningArtifact, ProvisioningPrecheck, ProvisioningPrecheckResult};

const UDID: &str = "00008140-001A2B3C4D5E801C";
const DAY: i64 = 86_400;

fn now() -> SystemTime {
    UNIX_EPOCH + Duration::from_secs(1_800_000_000)
}

fn after(seconds: i64) -> SystemTime {
    let span = Duration::from_secs(seconds.unsigned_abs());
    if seconds < 0 { now() - span } else { now() + span }
}

fn profile(expires_in: i64, devices: Option<&[&str]>, get_task_allow: bool) -> Vec<u8> {
    let text = |value: &str| Value::String(value.into());
    let date = |seconds| Value::Date(plist::Date::from(after(seconds)));
    let mut entitlements = Dictionary::new();
    entitlements.insert("application-identifier".into(), text("ABCDE12345.com.example.app"));
    entitlements.insert("get-task-allow".into(), Value::Boolean(get_task_allow));
    let mut root = Dictionary::new();
    root.insert("Name".into(), text("iOS Team Provisioning Profile: com.example.app"));
    root.insert("UUID".into(), text("11111111-2222-3333-4444-555555555555"));
    root.insert("TeamIdentifier".into(), Value::Array(vec![text("ABCDE12345")]));
    root.insert("CreationDate".into(), date(-DAY));
    root.insert("ExpirationDate".into(), date(expires_in));
    root.insert("Entitlements".into(), Value::Dictionary(entitlements));
    if let Some(devices) = devices {
        root.insert("ProvisionedDevices".into(), Value::Array(devices.iter().map(|d| text(d)).collect()));
    }
    let mut data = Vec::new();
    Value::Dictionary(root).to_writer_xml(&mut data).unwrap();
    data
}

/// A minimal arm64 Mach-O header with one `LC_BUILD_VERSION`.
fn mach_o(platform: u32) -> Vec<u8> {
    [
        0xFEED_FACF_u32,
        0x0100_000C,
        0,
        2, // magic, cputype, subtype, filetype
        1,
        24,
        0,
        0, // ncmds, sizeofcmds, flags, reserved
        0x32,
        24,
        platform,
        0,
        0,
        0,
    ]
    .into_iter()
    .flat_map(u32::to_le_bytes)
    .collect()
}

fn evaluate(artifact: ProvisioningArtifact) -> ProvisioningPrecheckResult {
    ProvisioningPrecheck::default().evaluate(&artifact, UDID, now())
}

fn with_profile(data: Vec<u8>) -> ProvisioningPrecheckResult {
    evaluate(ProvisioningArtifact { profile_data: Some(data), ..ProvisioningArtifact::default() })
}

fn code(result: &ProvisioningPrecheckResult) -> Option<&str> {
    result.diagnostic().map(|diagnostic| diagnostic.code.as_str())
}

fn assert_refused(result: ProvisioningPrecheckResult, expected: &str) {
    assert_eq!(code(&result), Some(expected));
    assert!(matches!(result, ProvisioningPrecheckResult::Refused(_)));
}

#[test]
fn a_udid_outside_the_profile_is_refused_before_upload() {
    assert_refused(with_profile(profile(DAY * 5, Some(&["OTHER"]), true)), "signature_invalid_for_udid");
}

#[test]
fn an_app_store_profile_is_refused_before_upload() {
    assert_refused(with_profile(profile(DAY * 60, None, false)), "store_build");
}

#[test]
fn an_expired_profile_is_refused() {
    assert_refused(with_profile(profile(-60, Some(&[UDID]), true)), "profile_expired");
}

#[test]
fn a_profile_close_to_the_end_is_allowed_with_a_warning_and_the_days_left() {
    let result = with_profile(profile(DAY + 100, Some(&[UDID]), true));
    let ProvisioningPrecheckResult::Allowed { profile, warning } = result else { panic!("expected allowed") };
    assert!(profile.is_some());
    let warning = warning.unwrap();
    assert_eq!(warning.code, "profile_expiring");
    assert!(warning.fields.contains(&DiagnosticField::new("daysRemaining", "1")));
}

#[test]
fn a_healthy_profile_passes_silently_and_no_profile_defers_to_the_device() {
    assert_eq!(code(&with_profile(profile(DAY * 6, Some(&[UDID]), true))), None);
    assert_eq!(
        evaluate(ProvisioningArtifact::default()),
        ProvisioningPrecheckResult::Allowed { profile: None, warning: None }
    );
}

#[test]
fn a_simulator_build_is_refused_by_mach_o_header_and_by_info_plist() {
    let header = |platform| ProvisioningArtifact {
        executable_header: Some(mach_o(platform)),
        ..ProvisioningArtifact::default()
    };
    assert_eq!(code(&evaluate(header(7))), Some("simulator_build"));
    assert_eq!(code(&evaluate(header(2))), None);
    let by_plist =
        ProvisioningArtifact { supported_platforms: vec!["iPhoneSimulator".into()], ..ProvisioningArtifact::default() };
    assert_eq!(code(&evaluate(by_plist)), Some("simulator_build"));
}
