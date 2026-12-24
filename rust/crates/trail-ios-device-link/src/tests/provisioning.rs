use std::time::{Duration, SystemTime, UNIX_EPOCH};

use trail_application::ApplicationDistribution;
use trail_ios_device_contracts::IosDeviceServiceFailure;

use crate::profile_expiry_policy::ProfileExpiryPolicy;
use crate::provisioning_profile::ProvisioningProfile;
use crate::provisioning_profile_decoder::ProvisioningProfileDecoder;
use crate::{IosDeviceFailureContext, IosDeviceFailureMapper};

const UDID: &str = "00008140-001A2B3C4D5E801C";

fn now() -> SystemTime {
    UNIX_EPOCH + Duration::from_secs(1_800_000_000)
}

struct Profile {
    expires_in: i64,
    devices: Option<&'static str>,
    all_devices: bool,
    get_task_allow: bool,
}

impl Default for Profile {
    fn default() -> Self {
        Self { expires_in: 86_400 * 5, devices: Some(UDID), all_devices: false, get_task_allow: true }
    }
}

fn date(offset: i64) -> plist::Value {
    let offset_from_now = Duration::from_secs(offset.unsigned_abs());
    let date = if offset < 0 { now() - offset_from_now } else { now() + offset_from_now };
    plist::Value::Date(date.into())
}

fn decode(profile: Profile) -> ProvisioningProfile {
    let mut entitlements = plist::Dictionary::new();
    entitlements.insert("application-identifier".to_owned(), "ABCDE12345.com.example.app".into());
    entitlements.insert("get-task-allow".to_owned(), profile.get_task_allow.into());
    let mut root = plist::Dictionary::new();
    root.insert("Name".to_owned(), "iOS Team Provisioning Profile: com.example.app".into());
    root.insert("UUID".to_owned(), "11111111-2222-3333-4444-555555555555".into());
    root.insert("TeamIdentifier".to_owned(), plist::Value::Array(vec!["ABCDE12345".into()]));
    root.insert("CreationDate".to_owned(), date(-86_400));
    root.insert("ExpirationDate".to_owned(), date(profile.expires_in));
    root.insert("Entitlements".to_owned(), plist::Value::Dictionary(entitlements));
    if let Some(device) = profile.devices {
        root.insert("ProvisionedDevices".to_owned(), plist::Value::Array(vec![device.into()]));
    }
    if profile.all_devices {
        root.insert("ProvisionsAllDevices".to_owned(), true.into());
    }
    let mut data = Vec::new();
    plist::Value::Dictionary(root).to_writer_xml(&mut data).unwrap();
    ProvisioningProfileDecoder::decode(&data).unwrap()
}

#[test]
fn a_bare_plist_decodes_into_the_fields_trail_uses() {
    let profile = decode(Profile::default());
    assert_eq!(profile.uuid, "11111111-2222-3333-4444-555555555555");
    assert_eq!(profile.team_identifier.as_deref(), Some("ABCDE12345"));
    assert!(profile.get_task_allow);
    assert_eq!(profile.distribution(), ApplicationDistribution::Development);
    assert!(profile.covers(&UDID.to_lowercase()));
    assert!(profile.covers("00008140001A2B3C4D5E801C"));
    assert!(!profile.covers("00008140-FFFFFFFFFFFFFFFF"));
}

#[test]
fn garbage_is_not_a_profile() {
    assert!(ProvisioningProfileDecoder::decode(b"not a profile").is_err());
}

#[test]
fn distribution_follows_the_device_list_and_get_task_allow() {
    let ad_hoc = decode(Profile { get_task_allow: false, ..Profile::default() });
    assert_eq!(ad_hoc.distribution(), ApplicationDistribution::AdHoc);
    let enterprise = decode(Profile { devices: None, all_devices: true, get_task_allow: false, ..Profile::default() });
    assert_eq!(enterprise.distribution(), ApplicationDistribution::Enterprise);
    assert!(enterprise.covers("anything"));
    let store = decode(Profile { devices: None, get_task_allow: false, ..Profile::default() });
    assert_eq!(store.distribution(), ApplicationDistribution::Store);
}

#[test]
fn the_device_diagnostic_ignores_other_devices_and_long_valid_profiles() {
    let expires_in = |expires_in| decode(Profile { expires_in, ..Profile::default() });
    let expiring = expires_in(3600);
    let other = decode(Profile { expires_in: 3600, devices: Some("OTHER"), ..Profile::default() });
    let valid = expires_in(86_400 * 30);
    let policy = ProfileExpiryPolicy::default();
    let code = |profiles: &[ProvisioningProfile]| {
        policy.device_diagnostic(profiles, UDID, now()).map(|diagnostic| diagnostic.code)
    };
    assert_eq!(code(std::slice::from_ref(&expiring)).as_deref(), Some("profile_expiring"));
    assert_eq!(code(&[expiring, valid]), None);
    assert_eq!(code(&[other]), None);
    assert_eq!(code(&[expires_in(-10)]).as_deref(), Some("profile_expired"));
}

#[test]
fn device_errors_map_to_diagnostics_by_context() {
    let code = |failure: &IosDeviceServiceFailure, context| {
        IosDeviceFailureMapper::diagnostic(failure, context).map(|diagnostic| diagnostic.code)
    };
    let refused = |message: &str| IosDeviceServiceFailure::Refused(message.to_owned());
    let action_error = refused("CoreDevice.ActionError 3: operation not permitted");
    assert_eq!(code(&action_error, IosDeviceFailureContext::AppAccess).as_deref(), Some("requires_dev_signed_app"));
    assert_eq!(code(&action_error, IosDeviceFailureContext::Other), None);

    let installd = refused(
        "installd: ApplicationVerificationFailed: A valid provisioning profile for this executable was not found (0xe8008015)",
    );
    assert_eq!(code(&installd, IosDeviceFailureContext::Install).as_deref(), Some("signature_invalid_for_udid"));
    let expired = refused("The provisioning profile has expired");
    assert_eq!(code(&expired, IosDeviceFailureContext::Install).as_deref(), Some("profile_expired"));

    let timeout = IosDeviceServiceFailure::Timeout("installd".to_owned());
    assert_eq!(code(&timeout, IosDeviceFailureContext::Install), None);
    assert_eq!(code(&refused("disk full"), IosDeviceFailureContext::Install), None);
}

#[test]
fn a_signed_envelope_decodes_into_the_profile_it_carries() {
    let profile = ProvisioningProfileDecoder::decode(include_bytes!("fixtures/signed.mobileprovision")).unwrap();
    assert_eq!(profile.name, "Example Profile");
    assert_eq!(profile.uuid, "11111111-2222-3333-4444-555555555555");
    assert_eq!(profile.team_identifier.as_deref(), Some("ABCDE12345"));
}
