//! The location persisted for devices that cannot be read back.

use std::sync::Arc;
use time::OffsetDateTime;
use trail_base::{DeviceId, DeviceNamespace};
use trail_location::*;
use trail_stream::{
    RuntimeLifecycleEvent, RuntimeLifecycleEventSink, RuntimeLifecycleTerminal, RuntimeLifecycleTerminalReason,
    RuntimeLifecycleTransition, RuntimeSessionLifecyclePhase,
};

fn device(namespace: DeviceNamespace, name: &str) -> DeviceId {
    DeviceId::new(namespace, name).unwrap()
}

fn entry(name: &str) -> LocationPersistedEntry {
    let coordinates = LocationCoordinates::new(-23.55, -46.63).unwrap();
    LocationPersistedEntry {
        coordinates,
        place: Some(LocationPlace::new(name, None, coordinates, None).unwrap()),
        applied_at: OffsetDateTime::from_unix_timestamp(1_700_000_000).unwrap(),
        boot_identity: "boot-1".into(),
    }
}

fn file() -> (tempfile::TempDir, std::path::PathBuf) {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("state").join("applied-v1.json");
    (directory, path)
}

#[test]
fn saves_per_device_and_a_new_store_reads_it_back() {
    let (_directory, path) = file();
    let phone = device(DeviceNamespace::IosDevice, "phone");
    let sim = device(DeviceNamespace::IosSimulator, "sim");
    let store = LocationPersistedStateStore::new(&path);
    store.save(entry("Office"), &phone);
    store.save(entry("Home"), &sim);

    let reloaded = LocationPersistedStateStore::new(&path);
    assert_eq!(reloaded.entry(&phone), Some(entry("Office")));
    assert_eq!(reloaded.entry(&sim), Some(entry("Home")));

    reloaded.remove(&phone);
    let again = LocationPersistedStateStore::new(&path);
    assert_eq!(again.entry(&phone), None);
    assert_eq!(again.entry(&sim), Some(entry("Home")));
}

#[test]
fn the_file_keeps_its_spelling() {
    let (_directory, path) = file();
    let sim = device(DeviceNamespace::IosSimulator, "sim");
    let mut stored = entry("Office");
    stored.coordinates = LocationCoordinates::new(-23.55, 46.0).unwrap();
    stored.place = None;
    LocationPersistedStateStore::new(&path).save(stored, &sim);
    assert_eq!(
        std::fs::read_to_string(&path).unwrap(),
        r#"{"devices":{"ios-simulator:sim":{"appliedAt":"2023-11-14T22:13:20Z","bootIdentity":"boot-1","coordinates":{"latitude":-23.55,"longitude":46}}},"schemaVersion":2}"#
    );
}

#[test]
fn android_devices_are_never_persisted() {
    let (_directory, path) = file();
    let emulator = device(DeviceNamespace::AndroidEmulator, "emu");
    let store = LocationPersistedStateStore::new(&path);
    store.save(entry("Office"), &emulator);
    assert_eq!(store.entry(&emulator), None);
    assert!(!path.exists());
}

#[test]
fn a_corrupt_file_reads_as_empty() {
    let (_directory, path) = file();
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(&path, b"not json").unwrap();
    let sim = device(DeviceNamespace::IosSimulator, "sim");
    assert_eq!(LocationPersistedStateStore::new(&path).entry(&sim), None);
}

fn event(
    device_id: &DeviceId,
    to: RuntimeSessionLifecyclePhase,
    reason: Option<RuntimeLifecycleTerminalReason>,
) -> RuntimeLifecycleEvent {
    RuntimeLifecycleEvent {
        timestamp_monotonic_nanoseconds: 1,
        duration_nanoseconds: None,
        daemon_boot_id: "boot".into(),
        device_id: device_id.clone(),
        session_id: Some("s".into()),
        generation: Some(1),
        correlation_id: "c".into(),
        owner: None,
        lease_id: None,
        claim: None,
        transition: RuntimeLifecycleTransition::Session { from: RuntimeSessionLifecyclePhase::Vacant, to },
        terminal: reason.map(RuntimeLifecycleTerminal::new),
    }
}

#[test]
fn a_device_transition_clears_the_entry_and_a_new_session_keeps_it() {
    let (_directory, path) = file();
    let sim = device(DeviceNamespace::IosSimulator, "sim");
    let persistence = Arc::new(LocationPersistedStateStore::new(&path));
    persistence.save(entry("Office"), &sim);
    let applied = LocationAppliedStateStore::new(Some(persistence.clone()));

    applied.record(event(&sim, RuntimeSessionLifecyclePhase::Creating, None));
    applied.record(event(
        &sim,
        RuntimeSessionLifecyclePhase::Retiring,
        Some(RuntimeLifecycleTerminalReason::IdleRetentionExpired),
    ));
    assert!(persistence.entry(&sim).is_some());
    applied.record(event(
        &sim,
        RuntimeSessionLifecyclePhase::Retiring,
        Some(RuntimeLifecycleTerminalReason::DeviceTransition),
    ));
    assert_eq!(persistence.entry(&sim), None);
}

#[test]
fn an_iphone_entry_ends_with_its_session() {
    let (_directory, path) = file();
    let phone = device(DeviceNamespace::IosDevice, "phone");
    let persistence = Arc::new(LocationPersistedStateStore::new(&path));
    persistence.save(entry("Office"), &phone);
    LocationAppliedStateStore::new(Some(persistence.clone())).record(event(
        &phone,
        RuntimeSessionLifecyclePhase::Closed,
        None,
    ));
    assert_eq!(persistence.entry(&phone), None);
}

#[test]
fn a_persisted_point_is_adopted_only_on_the_boot_it_was_applied_on() {
    let (_directory, path) = file();
    let sim = device(DeviceNamespace::IosSimulator, "sim");
    let persistence = Arc::new(LocationPersistedStateStore::new(&path));
    persistence.save(entry("Office"), &sim);
    let key = LocationSessionKey::new(sim.clone(), "s", 1);

    // Another boot (restart or erase while the daemon was down): nothing is adopted, entry dropped.
    let rebooted = LocationAppliedStateStore::new(Some(persistence.clone()));
    assert_eq!(rebooted.state_adopting_persisted(&key, "boot-2"), TrackedState::Unknown);
    assert_eq!(persistence.entry(&sim), None);

    persistence.save(entry("Office"), &sim);
    let same = LocationAppliedStateStore::new(Some(persistence));
    let adopted = same.state_adopting_persisted(&key, "boot-1");
    assert_eq!(
        adopted,
        TrackedState::Applied(LocationAppliedState::Set {
            coordinates: entry("Office").coordinates,
            provenance: LocationAppliedProvenance::Direct,
            revision: 1,
            place: entry("Office").place,
        })
    );
}

#[test]
fn trip_steps_stay_in_memory_and_the_position_it_stops_on_is_persisted() {
    let (_directory, path) = file();
    let sim = device(DeviceNamespace::IosSimulator, "sim");
    let persistence = Arc::new(LocationPersistedStateStore::new(&path));
    let store = LocationAppliedStateStore::new(Some(persistence.clone()));
    let key = LocationSessionKey::new(sim.clone(), "s", 1);
    let at = |degrees| LocationCoordinates::new(degrees, degrees).unwrap();

    store.record_set(at(1.0), None, LocationAppliedProvenance::Trip, &key, "boot-1");
    store.record_set(at(2.0), None, LocationAppliedProvenance::Trip, &key, "boot-1");
    assert_eq!(persistence.entry(&sim), None);
    assert!(!path.exists());

    store.persist_current(&key, "boot-1");
    let stored = persistence.entry(&sim).unwrap();
    assert_eq!((stored.coordinates, stored.boot_identity.as_str()), (at(2.0), "boot-1"));

    // A direct set persists at once.
    store.record_set(at(3.0), None, LocationAppliedProvenance::Direct, &key, "boot-1");
    assert_eq!(persistence.entry(&sim).unwrap().coordinates, at(3.0));
}
