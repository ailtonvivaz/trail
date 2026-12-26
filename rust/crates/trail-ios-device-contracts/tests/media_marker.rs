#![cfg(any(target_os = "macos", target_os = "linux", windows))]

use std::collections::HashSet;

use trail_ios_device_contracts::IosDeviceMediaMarker;
use uuid::Uuid;

#[test]
fn in_memory_a_marker_keeps_what_was_added_until_it_is_struck() {
    let marker = IosDeviceMediaMarker::new(None, "udid");
    let first = Uuid::new_v4();
    let second = Uuid::new_v4();
    marker.add(first);
    marker.add(second);
    marker.add(first);
    assert_eq!(marker.ids(), HashSet::from([first.to_string(), second.to_string()]));
    marker.remove(first);
    assert_eq!(marker.ids(), HashSet::from([second.to_string()]));
    marker.remove(second);
    assert!(marker.ids().is_empty());
}

#[test]
fn on_disk_a_marker_survives_the_daemon_per_device() {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("markers");
    let id = Uuid::new_v4();
    IosDeviceMediaMarker::new(Some(&path), "00008130-AAAA").add(id);

    let reborn = IosDeviceMediaMarker::new(Some(&path), "00008130-AAAA");
    assert_eq!(reborn.ids(), HashSet::from([id.to_string()]));
    assert!(IosDeviceMediaMarker::new(Some(&path), "00008130-BBBB").ids().is_empty());

    reborn.remove(id);
    assert!(IosDeviceMediaMarker::new(Some(&path), "00008130-AAAA").ids().is_empty());
    assert_eq!(std::fs::read_dir(&path).unwrap().count(), 0, "a struck marker leaves no file behind");
}

#[test]
fn a_udid_cannot_shape_a_path_outside_the_directory() {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("markers");
    IosDeviceMediaMarker::new(Some(&path), "../../etc/passwd").add(Uuid::new_v4());
    let files: Vec<_> = std::fs::read_dir(&path).unwrap().map(|entry| entry.unwrap().file_name()).collect();
    assert_eq!(files.len(), 1);
    assert_eq!(files[0].to_str(), Some("etcpasswd.media"));
}
