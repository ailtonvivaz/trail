use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use tempfile::TempDir;
use trail_application::SavedDeepLinkLimits;
use trail_daemon_services::{DaemonDeepLinkStore, DaemonDeepLinkStoreError, DaemonDeepLinkStoreLimits};
use trail_host::DaemonSecureFile;

const APP: &str = "com.example.app";

fn limited(directory: &TempDir, links: usize, bytes: usize) -> DaemonDeepLinkStore {
    let limits = DaemonDeepLinkStoreLimits::new(links, bytes).unwrap();
    DaemonDeepLinkStore::with(directory.path(), limits, Arc::new(SystemTime::now), Arc::new(uuid::Uuid::new_v4))
}

fn count(store: &DaemonDeepLinkStore, application_id: &str) -> usize {
    store.list(application_id).unwrap().links.len()
}

fn persisted_files(directory: &Path) -> Vec<PathBuf> {
    std::fs::read_dir(directory.join("deep-links").join("v1")).unwrap().map(|entry| entry.unwrap().path()).collect()
}

fn corrupt_reason(store: &DaemonDeepLinkStore, application_id: &str, file: &Path) -> String {
    let DaemonDeepLinkStoreError::CorruptCollection { application_id: app, path, reason } =
        store.list(application_id).unwrap_err()
    else {
        panic!("expected a corrupt collection");
    };
    assert_eq!(app, application_id);
    assert_eq!(std::fs::canonicalize(path).unwrap(), std::fs::canonicalize(file).unwrap());
    reason
}

#[test]
fn persists_newest_first_and_defaults_an_empty_name_to_the_url() {
    let directory = TempDir::new().unwrap();
    let timestamp = UNIX_EPOCH + Duration::from_secs(1_700_000_000);
    let store = DaemonDeepLinkStore::with(
        directory.path(),
        DaemonDeepLinkStoreLimits::default(),
        Arc::new(move || timestamp),
        Arc::new(uuid::Uuid::new_v4),
    );

    let first = store.save(APP, "sample://first", Some("First")).unwrap();
    let second = store.save(APP, "sample://second", Some("   ")).unwrap();
    let third = store.save(APP, "sample://third", None).unwrap();

    let collection = store.list(APP).unwrap();
    let ids: Vec<&str> = collection.links.iter().map(|link| link.id.as_str()).collect();
    assert_eq!(ids, [third.id.as_str(), second.id.as_str(), first.id.as_str()]);
    assert_eq!(collection.links[1].name, "sample://second");
    assert_eq!(collection.links[2].name, "First");
    assert!(collection.links.iter().all(|link| link.created_at == timestamp));
    assert!(collection.links.iter().all(|link| {
        link.id.starts_with("dl_")
            && link.id.len() <= SavedDeepLinkLimits::MAXIMUM_ID_BYTE_COUNT
            && link.id.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-')
    }));
    assert_eq!(DaemonDeepLinkStore::new(directory.path()).list(APP).unwrap(), collection);
}

#[test]
fn isolates_applications_and_hashes_their_names_away_from_filesystem_paths() {
    let directory = TempDir::new().unwrap();
    let store = DaemonDeepLinkStore::new(directory.path());
    let first = "com.example/../../one";
    let second = "com.example.two";

    store.save(first, "one://home", None).unwrap();
    store.save(second, "two://home", None).unwrap();

    assert_eq!(count(&store, first), 1);
    assert_eq!(count(&store, second), 1);
    let files = persisted_files(directory.path());
    assert_eq!(files.len(), 2);
    assert!(files.iter().all(|file| file.file_name().unwrap().to_str().unwrap().starts_with("app-")));
    assert!(files.iter().all(|file| file.parent().unwrap().file_name().unwrap() == "v1"));
}

#[test]
fn concurrent_saves_retain_every_update() {
    let directory = TempDir::new().unwrap();
    let store = limited(&directory, 128, 512 * 1_024);

    std::thread::scope(|scope| {
        for index in 0..100 {
            let store = &store;
            scope.spawn(move || store.save(APP, &format!("sample://item/{index}"), None).unwrap());
        }
    });

    let collection = store.list(APP).unwrap();
    assert_eq!(collection.links.len(), 100);
    assert_eq!(collection.links.iter().map(|link| &link.id).collect::<HashSet<_>>().len(), 100);
    assert_eq!(collection.links.iter().map(|link| &link.url).collect::<HashSet<_>>().len(), 100);
    assert_eq!(count(&DaemonDeepLinkStore::new(directory.path()), APP), 100);
}

#[test]
fn delete_is_scoped_idempotent_for_missing_ids_and_durable() {
    let directory = TempDir::new().unwrap();
    let store = DaemonDeepLinkStore::new(directory.path());
    let link = store.save(APP, "sample://delete-me", None).unwrap();

    assert!(!store.delete("com.example.other", &link.id).unwrap());
    assert!(store.delete(APP, &link.id).unwrap());
    assert!(!store.delete(APP, &link.id).unwrap());
    assert_eq!(count(&store, APP), 0);
    assert_eq!(count(&DaemonDeepLinkStore::new(directory.path()), APP), 0);
}

#[test]
fn rejects_relative_urls_and_unsafe_delete_identifiers() {
    let directory = TempDir::new().unwrap();
    let store = DaemonDeepLinkStore::new(directory.path());

    assert!(matches!(store.save(APP, "relative/path", None), Err(DaemonDeepLinkStoreError::Contract(_))));
    assert_eq!(store.delete(APP, "../unsafe"), Err(DaemonDeepLinkStoreError::InvalidIdentifier));
}

#[test]
fn enforces_collection_and_document_limits_without_publishing_failed_state() {
    let directory = TempDir::new().unwrap();
    let store = limited(&directory, 1, 16 * 1_024);
    store.save(APP, "sample://first", None).unwrap();

    assert!(store.save(APP, "sample://second", None).is_err());
    assert_eq!(count(&store, APP), 1);

    let small = TempDir::new().unwrap();
    let store = limited(&small, 10, 64);
    assert!(store.save(APP, "sample://will-not-fit", None).is_err());
    assert_eq!(count(&store, APP), 0);
}

#[test]
fn reports_corrupt_persisted_json_as_a_contextual_typed_error() {
    let directory = TempDir::new().unwrap();
    DaemonDeepLinkStore::new(directory.path()).save(APP, "sample://home", None).unwrap();
    let file = persisted_files(directory.path()).remove(0);
    DaemonSecureFile::write_atomically(b"{not-json", &file).unwrap();

    let reason = corrupt_reason(&DaemonDeepLinkStore::new(directory.path()), APP, &file);

    assert!(reason.starts_with("decode:"));
}

#[test]
fn rejects_a_document_whose_embedded_application_namespace_changed() {
    let directory = TempDir::new().unwrap();
    DaemonDeepLinkStore::new(directory.path()).save(APP, "sample://home", None).unwrap();
    let file = persisted_files(directory.path()).remove(0);
    let original = std::fs::read_to_string(&file).unwrap();
    let modified = original.replace(APP, "com.example.impostor");
    assert_ne!(modified, original);
    DaemonSecureFile::write_atomically(modified.as_bytes(), &file).unwrap();

    let reason = corrupt_reason(&DaemonDeepLinkStore::new(directory.path()), APP, &file);

    assert_eq!(reason, "application-identity-mismatch");
}

#[test]
fn atomic_persistence_leaves_no_temporary_files() {
    let directory = TempDir::new().unwrap();
    DaemonDeepLinkStore::new(directory.path()).save(APP, "sample://home", None).unwrap();

    let files = persisted_files(directory.path());

    assert_eq!(files.len(), 1);
    assert_eq!(files[0].extension().unwrap(), "json");
}

#[test]
fn identifier_collision_fails_deterministically_without_losing_the_first_link() {
    let directory = TempDir::new().unwrap();
    let store = DaemonDeepLinkStore::with(
        directory.path(),
        DaemonDeepLinkStoreLimits::default(),
        Arc::new(SystemTime::now),
        Arc::new(|| uuid::Uuid::from_u128(1)),
    );
    store.save(APP, "sample://first", None).unwrap();

    assert_eq!(store.save(APP, "sample://second", None), Err(DaemonDeepLinkStoreError::IdentifierGenerationFailed));
    assert_eq!(count(&store, APP), 1);
}
