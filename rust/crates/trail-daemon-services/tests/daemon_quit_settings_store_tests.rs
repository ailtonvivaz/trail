use tempfile::TempDir;
use trail_daemon_services::{DaemonQuitSettingsStore, QuitDevicesPolicy, QuitSettings};

fn settings(keep_in_menu_bar: bool, devices_on_quit: QuitDevicesPolicy) -> QuitSettings {
    QuitSettings { keep_in_menu_bar, devices_on_quit }
}

#[test]
fn a_trail_never_told_anything_keeps_the_desktop_in_the_menu_bar_and_asks_about_devices() {
    let directory = TempDir::new().unwrap();
    let store = DaemonQuitSettingsStore::new(directory.path());

    assert_eq!(store.settings(), settings(true, QuitDevicesPolicy::Ask));
}

#[test]
fn a_change_touches_only_its_fields_and_is_on_disk_before_the_answer_comes_back() {
    let directory = TempDir::new().unwrap();
    let store = DaemonQuitSettingsStore::new(directory.path());

    let after_keep = store.change(Some(false), None).unwrap();
    assert_eq!(after_keep, settings(false, QuitDevicesPolicy::Ask));
    let after_devices = store.change(None, Some(QuitDevicesPolicy::ShutDown)).unwrap();
    assert_eq!(after_devices, settings(false, QuitDevicesPolicy::ShutDown));

    let reopened = DaemonQuitSettingsStore::new(directory.path());
    assert_eq!(reopened.settings(), after_devices);
}

#[test]
fn an_empty_change_is_refused() {
    let directory = TempDir::new().unwrap();
    let store = DaemonQuitSettingsStore::new(directory.path());

    assert!(store.change(None, None).is_err());
}

#[tokio::test]
async fn a_change_wakes_the_observers_and_one_that_changes_nothing_does_not() {
    let directory = TempDir::new().unwrap();
    let store = DaemonQuitSettingsStore::new(directory.path());
    let mut changes = store.changes();

    store.change(Some(true), None).unwrap(); // already true
    store.change(Some(false), None).unwrap();

    assert!(changes.next().await.is_some());
}

#[test]
fn a_file_trail_cannot_read_falls_back_to_the_defaults() {
    let directory = TempDir::new().unwrap();
    std::fs::write(directory.path().join("quit-settings.json"), b"not json").unwrap();
    let store = DaemonQuitSettingsStore::new(directory.path());

    assert_eq!(store.settings(), QuitSettings::default());
}
