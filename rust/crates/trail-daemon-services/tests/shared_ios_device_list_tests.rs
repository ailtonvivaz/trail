use std::path::PathBuf;
use std::sync::Arc;

use tempfile::TempDir;
use trail_base::{DeviceId, DeviceNamespace, DevicePlatform};
use trail_daemon_services::{SharedIosDevice, SharedIosDeviceList, SharedListRecordingKnownDeviceStore};
use trail_device::{InMemoryKnownDeviceStore, KnownDevice, KnownDeviceStore};

fn file(directory: &TempDir) -> PathBuf {
    directory.path().join("Trail-shared").join("ios-devices.json")
}

fn seen(udid: &str, last_seen_milliseconds: i64) -> SharedIosDevice {
    SharedIosDevice { udid: udid.to_owned(), last_seen_milliseconds }
}

#[tokio::test]
async fn a_udid_written_by_one_process_is_read_by_another_and_the_newest_sighting_wins() {
    let directory = TempDir::new().unwrap();
    let first = SharedIosDeviceList::new(Some(file(&directory)));
    first.record(vec![seen("UDID-A", 100), seen("UDID-B", 50)]).await;
    first.record(vec![seen("UDID-A", 40), seen("UDID-B", 90)]).await;
    let second = SharedIosDeviceList::new(Some(file(&directory)));
    assert_eq!(second.entries().await, [seen("UDID-A", 100), seen("UDID-B", 90)]);
}

#[tokio::test]
async fn an_iphone_not_seen_for_longer_than_the_maximum_age_leaves_the_list() {
    let directory = TempDir::new().unwrap();
    let list = SharedIosDeviceList::new(Some(file(&directory)));
    list.record(vec![seen("UDID-OLD", 1_000)]).await;
    list.record(vec![seen("UDID-NEW", 1_001 + SharedIosDeviceList::MAXIMUM_AGE_MILLISECONDS)]).await;
    assert_eq!(list.udids().await, ["UDID-NEW"]);
}

#[tokio::test]
async fn an_unreadable_file_is_empty_and_the_next_sighting_rewrites_it() {
    let directory = TempDir::new().unwrap();
    let file = file(&directory);
    std::fs::create_dir_all(file.parent().unwrap()).unwrap();
    std::fs::write(&file, "not json").unwrap();
    let list = SharedIosDeviceList::new(Some(file));
    assert!(list.udids().await.is_empty());
    list.record(vec![seen("UDID-A", 1)]).await;
    assert_eq!(list.udids().await, ["UDID-A"]);
}

#[tokio::test]
async fn without_a_file_nothing_is_read_or_written() {
    let list = SharedIosDeviceList::new(None);
    list.record(vec![seen("UDID-A", 1)]).await;
    assert!(list.udids().await.is_empty());
}

#[tokio::test]
async fn the_known_device_store_copies_iphones_alone_into_the_shared_list() {
    let directory = TempDir::new().unwrap();
    let shared = Arc::new(SharedIosDeviceList::new(Some(file(&directory))));
    let store = SharedListRecordingKnownDeviceStore::new(Arc::new(InMemoryKnownDeviceStore::default()), shared.clone());
    let phone = DeviceId::new(DeviceNamespace::IosDevice, "UDID-PHONE").unwrap();
    let pixel = DeviceId::new(DeviceNamespace::AndroidDevice, "serial-1").unwrap();
    store
        .save(vec![
            KnownDevice::new(phone, DevicePlatform::Ios, "Phone", "iOS 27", 1, 7),
            KnownDevice::new(pixel, DevicePlatform::Android, "Pixel", "Android 16", 1, 9),
        ])
        .await
        .unwrap();
    assert_eq!(shared.entries().await, [seen("UDID-PHONE", 7)]);
    assert_eq!(store.load().await.len(), 2);
}
