use std::collections::BTreeMap;
use std::os::unix::fs::PermissionsExt;

use super::support::*;
use crate::SimulatorOverrideStore;

struct Root {
    directory: tempfile::TempDir,
}

impl Root {
    fn new() -> Self {
        Self { directory: tempfile::tempdir().unwrap() }
    }

    fn store(&self) -> SimulatorOverrideStore {
        SimulatorOverrideStore::with_root("SIM-A", self.directory.path())
    }

    fn seed(&self, entries: &[(&str, bool)]) {
        let value = entries.iter().map(|(label, off)| ((*label).to_owned(), plist::Value::Boolean(*off))).collect();
        write_plist(&self.store().file(), plist::Value::Dictionary(value));
    }
}

fn entries(values: &[(&str, bool)]) -> BTreeMap<String, bool> {
    values.iter().map(|(label, off)| ((*label).to_owned(), *off)).collect()
}

#[test]
fn a_device_that_never_booted_has_an_empty_store() {
    let root = Root::new();

    assert_eq!(root.store().read().unwrap(), BTreeMap::new());
    assert!(!root.store().exists());
}

#[test]
fn disabling_keeps_what_the_runtime_wrote() {
    let root = Root::new();
    root.seed(&[("com.apple.companionappd", false)]);

    let mutation = root.store().disable(["com.apple.apsd", "com.apple.triald"]).unwrap();

    assert_eq!(
        root.store().read().unwrap(),
        entries(&[("com.apple.companionappd", false), ("com.apple.apsd", true), ("com.apple.triald", true)])
    );
    assert_eq!(mutation.disabled_labels, strings(&["com.apple.apsd", "com.apple.triald"]));
    assert!(mutation.previous_values.is_empty());
}

#[test]
fn an_overwritten_value_is_remembered() {
    let root = Root::new();
    root.seed(&[("com.apple.apsd", false)]);

    let mutation = root.store().disable(["com.apple.apsd"]).unwrap();

    assert_eq!(mutation.previous_values, entries(&[("com.apple.apsd", false)]));
}

#[test]
fn a_label_already_disabled_is_left_alone() {
    let root = Root::new();
    root.seed(&[("com.apple.apsd", true)]);

    let mutation = root.store().disable(["com.apple.apsd", "com.apple.triald"]).unwrap();

    assert_eq!(mutation.disabled_labels, strings(&["com.apple.triald"]));
    assert_eq!(root.store().read().unwrap().get("com.apple.apsd"), Some(&true));
}

#[test]
fn undoing_removes_what_trail_added_and_restores_what_it_overwrote() {
    let root = Root::new();
    let original = [("com.apple.companionappd", false), ("com.apple.apsd", false)];
    root.seed(&original);
    let mutation = root.store().disable(["com.apple.apsd", "com.apple.triald"]).unwrap();

    assert!(root.store().revert(&mutation).unwrap());

    assert_eq!(root.store().read().unwrap(), entries(&original));
}

#[test]
fn undoing_twice_is_a_no_op() {
    let root = Root::new();
    let mutation = root.store().disable(["com.apple.apsd"]).unwrap();

    assert!(root.store().revert(&mutation).unwrap());
    assert!(!root.store().revert(&mutation).unwrap());
    assert!(root.store().read().unwrap().is_empty());
}

#[test]
fn disabling_nothing_writes_nothing() {
    let root = Root::new();

    let mutation = root.store().disable(Vec::<String>::new()).unwrap();

    assert!(mutation.is_empty());
    assert!(!root.store().exists());
}

#[test]
fn the_store_is_an_xml_plist_0644_in_a_0700_directory() {
    let root = Root::new();
    let store = root.store();

    store.disable(["com.apple.apsd"]).unwrap();

    let data = std::fs::read(store.file()).unwrap();
    assert!(data.starts_with(b"<?xml"));
    let value: plist::Value = plist::from_bytes(&data).unwrap();
    assert_eq!(value, dictionary([("com.apple.apsd", true.into())]));
    let mode = |path: std::path::PathBuf| std::fs::metadata(path).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode(store.file()), 0o644);
    assert_eq!(mode(store.directory()), 0o700);
}

#[test]
fn the_store_lives_in_the_devices_own_core_simulator_directory() {
    assert_eq!(
        SimulatorOverrideStore::new("7D0E109F").file().to_string_lossy(),
        "/private/var/tmp/com.apple.CoreSimulator.SimDevice.7D0E109F/disabled.plist"
    );
}

#[test]
fn a_store_that_is_not_a_dictionary_of_booleans_fails() {
    let root = Root::new();
    write_plist(&root.store().file(), dictionary([("com.apple.apsd", "yes".into())]));

    assert!(root.store().read().is_err());
}
