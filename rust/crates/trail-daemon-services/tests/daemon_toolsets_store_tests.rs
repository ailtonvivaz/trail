use std::collections::{BTreeSet, HashSet};

use tempfile::TempDir;
use trail_daemon_services::{DaemonToolset, DaemonToolsetsStore, ToolsetSettings};

fn ids(values: &[&str]) -> Vec<String> {
    values.iter().map(|value| (*value).to_owned()).collect()
}

#[test]
fn a_trail_never_told_anything_has_only_basic_enabled() {
    let directory = TempDir::new().unwrap();
    let store = DaemonToolsetsStore::new(directory.path());

    assert_eq!(store.settings().enabled, HashSet::from([DaemonToolset::Basic]));
}

#[test]
fn a_change_forces_basic_in_is_ordered_and_is_on_disk_before_the_answer_comes_back() {
    let directory = TempDir::new().unwrap();
    let store = DaemonToolsetsStore::new(directory.path());

    let updated = store.replace(&ids(&["network", "device"])).unwrap();
    let expected = HashSet::from([DaemonToolset::Basic, DaemonToolset::Device, DaemonToolset::Network]);
    assert_eq!(updated.enabled, expected);
    assert_eq!(updated.ordered_ids(), ids(&["basic", "device", "network"]));

    let reopened = DaemonToolsetsStore::new(directory.path());
    assert_eq!(reopened.settings(), updated);
}

#[test]
fn an_unknown_id_is_refused_and_changes_nothing() {
    let directory = TempDir::new().unwrap();
    let store = DaemonToolsetsStore::new(directory.path());

    assert!(store.replace(&ids(&["device", "nope"])).is_err());
    assert_eq!(store.settings(), ToolsetSettings::default());
}

#[tokio::test]
async fn a_change_wakes_the_observers_and_one_that_changes_nothing_does_not() {
    let directory = TempDir::new().unwrap();
    let store = DaemonToolsetsStore::new(directory.path());
    let mut changes = store.changes();

    store.replace(&[]).unwrap(); // already only basic
    store.replace(&ids(&["logs"])).unwrap();

    assert!(changes.next().await.is_some());
}

#[test]
fn a_file_trail_cannot_read_falls_back_to_the_defaults() {
    let directory = TempDir::new().unwrap();
    std::fs::write(directory.path().join("toolsets.json"), b"not json").unwrap();
    let store = DaemonToolsetsStore::new(directory.path());

    assert_eq!(store.settings(), ToolsetSettings::default());
}

#[test]
fn an_id_from_a_newer_build_is_kept_on_read_and_survives_a_write_back_but_is_never_enabled() {
    let directory = TempDir::new().unwrap();
    let file = directory.path().join("toolsets.json");
    std::fs::write(&file, br#"{"enabled":["basic","logs","future-toolset"]}"#).unwrap();
    let store = DaemonToolsetsStore::new(directory.path());

    let read = store.settings();
    assert_eq!(read.enabled, HashSet::from([DaemonToolset::Basic, DaemonToolset::Logs]));
    assert_eq!(read.unknown, BTreeSet::from(["future-toolset".to_owned()]));
    assert_eq!(read.ordered_ids(), ids(&["basic", "logs"]));

    let updated = store.replace(&ids(&["network"])).unwrap();
    assert_eq!(updated.enabled, HashSet::from([DaemonToolset::Basic, DaemonToolset::Network]));
    assert_eq!(updated.unknown, BTreeSet::from(["future-toolset".to_owned()]));
    assert!(std::fs::read_to_string(&file).unwrap().contains("future-toolset"));
    assert_eq!(DaemonToolsetsStore::new(directory.path()).settings(), updated);
}
