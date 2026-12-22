use std::collections::BTreeSet;

use trail_base::{TrailError, TrailErrorCode};

use crate::testing::*;
use crate::{
    DeviceDisconnection, DeviceHolder, DeviceLockErrors, DeviceOwnershipRegistry, OwnedDeviceSet,
    UnsharedDeviceOwnershipRegistry,
};

#[test]
fn the_locked_error_is_actionable_and_retryable() {
    let error = TrailError::device_locked("perception");
    assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
    assert!(error.retryable);
    assert!(details(&error).contains(&("reason", "device_locked")));
    assert!(error.message.contains("unlock"));
}

#[test]
fn a_disconnection_keeps_an_unknown_outcome_unknown() {
    let device = id(IosDevice, "00008150-001A2B3C4D5E6F70");
    let unknown =
        TrailError::new(TrailErrorCode::ActionOutcomeUnknown, "?").detail("reason", "other");
    let marked = unknown.disconnecting(&device);
    assert_eq!(marked.code, TrailErrorCode::ActionOutcomeUnknown);
    assert!(!marked.retryable);
    assert!(marked.is_device_disconnection());
    let other = TrailError::new(TrailErrorCode::Timeout, "?").disconnecting(&device);
    assert_eq!(other.code, TrailErrorCode::DeviceNotReady);
    assert!(other.is_device_disconnection());
}

#[test]
fn a_holder_answers_with_who_it_is() {
    let holder = DeviceHolder {
        process_id: 42,
        data_home: "/Users/dev/trail".into(),
        executable: Some("/Users/dev/traild".into()),
        build_identity: None,
        since_milliseconds: 7,
    };
    let error = holder.in_use_error(&id(IosSimulator, "A"), None);
    assert_eq!(error.code, TrailErrorCode::DeviceInUse);
    assert!(!error.retryable);
    assert_eq!(
        details(&error),
        [
            ("deviceId", "ios-simulator:A"),
            ("holderProcessId", "42"),
            ("holderDataHome", "/Users/dev/trail"),
            ("holderSince", "7"),
            ("holderExecutable", "/Users/dev/traild"),
        ]
    );
    let json = serde_json::to_string(&holder).unwrap();
    assert!(json.starts_with(r#"{"processID":42,"dataHome":"#), "{json}");
}

#[tokio::test]
async fn owned_devices_are_published_now_and_after_every_change() {
    let set = OwnedDeviceSet::new();
    let device = id(AndroidEmulator, "a");
    let mut observed = set.observe();
    assert_eq!(observed.next().await, Some(BTreeSet::new()));
    set.insert(device.clone());
    assert_eq!(
        observed.next().await,
        Some(BTreeSet::from([device.clone()]))
    );
    set.insert(device.clone());
    set.remove(&device);
    assert_eq!(observed.next().await, Some(BTreeSet::new()));
}

#[tokio::test]
async fn an_unshared_registry_owns_what_it_opens_and_releases_once() {
    let registry = UnsharedDeviceOwnershipRegistry::new();
    let device = id(AndroidEmulator, "a");
    let mut changes = registry.holder_changes();
    let ownership = registry.acquire(&device).unwrap();
    assert!(changes.next().await.is_some());
    let mut owned = registry.owned_devices();
    assert_eq!(owned.next().await, Some(BTreeSet::from([device.clone()])));
    ownership.release();
    assert_eq!(owned.next().await, Some(BTreeSet::new()));
    let _again = registry.acquire(&device).unwrap();
    assert_eq!(owned.next().await, Some(BTreeSet::from([device.clone()])));
    ownership.release();
    assert!(registry.foreign_holder(&device).is_none());
    assert_eq!(registry.request_release(&device, 1).await.unwrap(), None);
}
