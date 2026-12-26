//! Saved places: persistence, validation and what a use changes.

use std::path::PathBuf;
use time::OffsetDateTime;
use trail_location::*;
use uuid::Uuid;

fn seconds(value: i64) -> OffsetDateTime {
    OffsetDateTime::from_unix_timestamp(value).unwrap()
}

fn fixture() -> (tempfile::TempDir, PathBuf) {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("locations.json");
    (directory, path)
}

/// Whole-second dates: the store persists no fractions. `pinned` keeps a place out of the recents
/// pruning.
fn place(name: &str, pinned: bool) -> SavedLocationPlace {
    SavedLocationPlace::new(
        Uuid::new_v4(),
        name,
        None,
        LocationCoordinates::new(-23.5505, -46.6333).unwrap(),
        None,
        pinned,
        seconds(2),
        seconds(1),
        seconds(2),
    )
    .unwrap()
}

#[test]
fn persists_places_and_reloads_them() {
    let (_directory, path) = fixture();
    let store = LocationPlacesStore::new(&path).unwrap();
    let office = place("Office", false);
    store.upsert(office.clone()).unwrap();

    let reloaded = LocationPlacesStore::new(&path).unwrap();
    assert_eq!(reloaded.snapshot().places, std::slice::from_ref(&office));
    assert_eq!(
        std::fs::read_to_string(&path).unwrap(),
        format!(
            r#"{{"places":[{{"coordinates":{{"latitude":-23.5505,"longitude":-46.6333}},"createdAt":"1970-01-01T00:00:01Z","id":"{}","lastUsedAt":"1970-01-01T00:00:02Z","name":"Office","pinned":false,"updatedAt":"1970-01-01T00:00:02Z"}}],"schemaVersion":1}}"#,
            office.id.to_string().to_uppercase()
        )
    );
}

#[test]
fn saving_or_pinning_from_a_stale_copy_keeps_the_use_the_daemon_recorded() {
    let (_directory, path) = fixture();
    let store = LocationPlacesStore::new(&path).unwrap();
    let stale = place("Office", false);
    store.upsert(stale.clone()).unwrap();
    let used_at = seconds(4_000_000_000);
    let used = LocationPlace::new("Office", None, stale.coordinates, None).unwrap();
    store.remember(&used, used_at).unwrap();

    // The client pins from the copy it read before the use.
    let mut pinned = stale.clone();
    pinned.pinned = true;
    pinned.updated_at = used_at;
    store.upsert(pinned).unwrap();

    let saved = store.snapshot().places.into_iter().find(|saved| saved.id == stale.id).unwrap();
    assert!(saved.pinned);
    assert_eq!(saved.last_used_at, used_at);
    assert_eq!(saved.created_at, stale.created_at);
}

#[test]
fn concurrent_mutations_retain_every_unique_value() {
    let (_directory, path) = fixture();
    let store = LocationPlacesStore::new(&path).unwrap();
    std::thread::scope(|scope| {
        for index in 0..40 {
            let store = &store;
            scope.spawn(move || store.upsert(place(&format!("Place {index}"), true)).unwrap());
        }
    });
    assert_eq!(store.snapshot().places.len(), 40);
    assert_eq!(LocationPlacesStore::new(&path).unwrap().snapshot().places.len(), 40);
}

#[test]
fn rejects_corrupt_data_without_overwriting_it() {
    let (_directory, path) = fixture();
    let corrupt = b"{\"schemaVersion\":99}";
    std::fs::write(&path, corrupt).unwrap();
    assert!(LocationPlacesStore::new(&path).is_err());
    assert_eq!(std::fs::read(&path).unwrap(), corrupt);
}

#[test]
fn another_schema_is_a_corrupt_store() {
    let (_directory, path) = fixture();
    std::fs::write(&path, b"{\"schemaVersion\":99,\"places\":[]}").unwrap();
    assert_eq!(LocationPlacesStore::new(&path).err(), Some(LocationPlacesError::CorruptStore));
}

#[test]
fn models_trim_names_and_reject_invalid_values() {
    assert_eq!(place("  Home  ", false).name, "Home");
    let origin = LocationCoordinates::new(0.0, 0.0).unwrap();
    assert!(LocationPlace::new("   ", None, origin, None).is_err());
    assert!(LocationCoordinates::new(91.0, 0.0).is_err());
}

#[test]
fn unpinned_recents_are_pruned_and_pinned_ones_stay() {
    let (_directory, path) = fixture();
    let store = LocationPlacesStore::new(&path).unwrap();
    let kept = place("Kept", true);
    store.upsert(kept.clone()).unwrap();
    for index in 0..31i32 {
        let coordinates = LocationCoordinates::new(f64::from(index), 0.0).unwrap();
        let visited = LocationPlace::new(&format!("Recent {index}"), None, coordinates, None).unwrap();
        store.remember(&visited, seconds(10 + i64::from(index))).unwrap();
    }
    let recents = store.snapshot().recents();
    assert_eq!(recents.len(), 31);
    assert_eq!(recents[0].id, kept.id);
    assert_eq!(recents[1].name, "Recent 30");
    assert!(recents.iter().all(|saved| saved.name != "Recent 0"));
}
