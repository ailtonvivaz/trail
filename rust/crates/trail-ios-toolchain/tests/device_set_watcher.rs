#![cfg(target_os = "macos")]

use std::path::{Path, PathBuf};
use std::time::Duration;

use trail_base::EventStream;
use trail_ios_toolchain::ios_device_set_changes;

const FIRST: &str = "00000000-0000-4000-8000-000000000001";
const SECOND: &str = "00000000-0000-4000-8000-000000000002";

fn root() -> (tempfile::TempDir, PathBuf) {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().canonicalize().unwrap();
    (directory, path)
}

fn write_atomically(path: &Path, text: &str) {
    let staged = path.with_extension("staged");
    std::fs::write(&staged, text).unwrap();
    std::fs::rename(staged, path).unwrap();
}

async fn signal(changes: &mut EventStream<()>) -> Option<()> {
    tokio::time::timeout(Duration::from_secs(30), changes.next()).await.expect("no signal")
}

#[tokio::test]
async fn a_plist_replaced_a_device_created_and_one_deleted_each_signal() {
    let (_directory, root) = root();
    let set = root.join("Devices");
    let device = set.join(FIRST);
    std::fs::create_dir_all(&device).unwrap();
    std::fs::write(device.join("device.plist"), "state=1").unwrap();
    let mut changes = ios_device_set_changes(&set, &root);

    // Boot: CoreSimulator rewrites the device's plist (atomically, by rename).
    write_atomically(&device.join("device.plist"), "state=3");
    assert_eq!(signal(&mut changes).await, Some(()));

    // `simctl create`: a new device folder with its plist.
    let created = set.join(SECOND);
    std::fs::create_dir_all(&created).unwrap();
    std::fs::write(created.join("device.plist"), "state=1").unwrap();
    assert_eq!(signal(&mut changes).await, Some(()));

    // `simctl delete`.
    std::fs::remove_dir_all(&created).unwrap();
    assert_eq!(signal(&mut changes).await, Some(()));
}

#[tokio::test]
async fn a_write_under_a_devices_data_folder_or_a_stray_file_is_no_signal() {
    let (_directory, root) = root();
    let set = root.join("Devices");
    let device = set.join(FIRST);
    let data = device.join("data");
    std::fs::create_dir_all(&data).unwrap();
    std::fs::write(device.join("device.plist"), "state=1").unwrap();
    let mut changes = ios_device_set_changes(&set, &root);

    std::fs::write(data.join("cache.db"), "cache").unwrap();
    std::fs::write(set.join(".DS_Store"), "finder").unwrap();
    assert!(tokio::time::timeout(Duration::from_millis(300), changes.next()).await.is_err());

    // The real change is the first signal.
    write_atomically(&device.join("device.plist"), "state=3");
    assert_eq!(signal(&mut changes).await, Some(()));
}

#[tokio::test]
async fn a_device_set_created_after_the_watch_began_is_followed() {
    let (_directory, root) = root();
    let set = root.join("CoreSimulator/Devices");
    let mut changes = ios_device_set_changes(&set, &root);

    let device = set.join(FIRST);
    std::fs::create_dir_all(&device).unwrap();
    std::fs::write(device.join("device.plist"), "state=1").unwrap();
    assert_eq!(signal(&mut changes).await, Some(()));
}
