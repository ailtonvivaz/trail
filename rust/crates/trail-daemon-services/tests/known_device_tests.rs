use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use tempfile::TempDir;
use tokio::sync::{Semaphore, watch};
use trail_base::{DeviceId, DeviceNamespace, DevicePlatform, TrailResult};
use trail_daemon_services::{FileKnownDeviceStore, KnownDeviceTracker};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceDiscoverySnapshot, DeviceObservedState, DeviceTransport, KnownDevice,
    KnownDeviceStore, PhysicalDeviceConnection,
};

fn record() -> KnownDevice {
    let device_id = DeviceId::new(DeviceNamespace::IosDevice, "abc").unwrap();
    KnownDevice::new(device_id, DevicePlatform::Ios, "Phone", "iOS 27", 1, 2)
}

fn phone(native_id: &str) -> DeviceDescriptor {
    let device_id = DeviceId::new(DeviceNamespace::IosDevice, native_id).unwrap();
    let mut init = DeviceDescriptorInit::new(device_id, "Test iPhone", "iOS 27.1", DeviceObservedState::Started, 1);
    init.boot_identity = Some(format!("boot-{native_id}"));
    let connection =
        PhysicalDeviceConnection::new([DeviceTransport::Usb], DeviceTransport::Usb, "iPhone18,1", None, None);
    init.physical_connection = Some(connection.unwrap());
    DeviceDescriptor::new(init).unwrap()
}

#[tokio::test]
async fn the_store_round_trips_its_records_and_writes_under_devices_known_devices_json() {
    let directory = TempDir::new().unwrap();
    let store = FileKnownDeviceStore::new(directory.path());
    assert!(store.load().await.is_empty());
    let mut record = record();
    record.hardware_model = Some("iPhone18,1".to_owned());
    record.last_transport = Some(DeviceTransport::Usb);

    store.save(vec![record.clone()]).await.unwrap();

    assert_eq!(store.load().await, [record]);
    let file = directory.path().join("devices").join("known-devices.json");
    assert!(file.exists());
    // An atomic write leaves no sibling temp file behind.
    let siblings: Vec<_> =
        std::fs::read_dir(file.parent().unwrap()).unwrap().map(|entry| entry.unwrap().file_name()).collect();
    assert_eq!(siblings, ["known-devices.json"]);
    let text = std::fs::read_to_string(file).unwrap();
    assert!(text.contains("\"devices\""));
    assert!(!text.contains("version"));
}

#[tokio::test]
async fn an_unreadable_file_is_empty_and_the_next_save_replaces_it() {
    let directory = TempDir::new().unwrap();
    let file = directory.path().join("devices").join("known-devices.json");
    std::fs::create_dir_all(file.parent().unwrap()).unwrap();
    std::fs::write(&file, b"not json").unwrap();
    let store = FileKnownDeviceStore::new(directory.path());
    assert!(store.load().await.is_empty());

    store.save(vec![record()]).await.unwrap();

    assert_eq!(store.load().await, [record()]);
}

/// A store whose next save can be held until released; it records every save in order.
struct GatedStore {
    saves: Mutex<Vec<Vec<DeviceId>>>,
    concurrent: AtomicUsize,
    maximum_concurrent: AtomicUsize,
    armed: AtomicBool,
    holding: watch::Sender<bool>,
    gate: Semaphore,
}

#[async_trait]
impl KnownDeviceStore for GatedStore {
    async fn load(&self) -> Vec<KnownDevice> {
        Vec::new()
    }

    async fn save(&self, devices: Vec<KnownDevice>) -> TrailResult<()> {
        let concurrent = self.concurrent.fetch_add(1, Ordering::SeqCst) + 1;
        self.maximum_concurrent.fetch_max(concurrent, Ordering::SeqCst);
        if self.armed.swap(false, Ordering::SeqCst) {
            self.holding.send_replace(true);
            self.gate.acquire().await.unwrap().forget();
        }
        self.saves.lock().unwrap().push(devices.into_iter().map(|device| device.device_id).collect());
        self.concurrent.fetch_sub(1, Ordering::SeqCst);
        Ok(())
    }
}

#[tokio::test]
async fn a_forgotten_device_is_not_written_back_by_a_discovery_that_overlaps_the_forget() {
    let (a, b) = (phone("iphone-a"), phone("iphone-b"));
    let store = Arc::new(GatedStore {
        saves: Mutex::default(),
        concurrent: AtomicUsize::new(0),
        maximum_concurrent: AtomicUsize::new(0),
        armed: AtomicBool::new(false),
        holding: watch::Sender::new(false),
        gate: Semaphore::new(0),
    });
    let present = Arc::new(Mutex::new(vec![a.clone()]));
    let seen = present.clone();
    let tracker = Arc::new(KnownDeviceTracker::new(
        Arc::new(move || {
            let devices = seen.lock().unwrap().clone();
            Box::pin(async move {
                DeviceDiscoverySnapshot {
                    devices,
                    diagnostics: Vec::new(),
                    not_configured: Vec::new(),
                    configuration_required: false,
                }
            })
        }),
        store.clone(),
    ));
    tracker.snapshot().await;
    assert_eq!(*store.saves.lock().unwrap(), [vec![a.device_id.clone()]]);

    // Forget A, its save held in the store; meanwhile a discovery finds B.
    store.armed.store(true, Ordering::SeqCst);
    let forgetting = tokio::spawn({
        let (tracker, device_id) = (tracker.clone(), a.device_id.clone());
        async move { tracker.forget(&device_id).await }
    });
    store.holding.subscribe().wait_for(|holding| *holding).await.unwrap();
    *present.lock().unwrap() = vec![b.clone()];
    let discovering = tokio::spawn({
        let tracker = tracker.clone();
        async move { tracker.snapshot().await }
    });
    // Give the discovery every chance to reach the store while the forget save is held.
    for _ in 0..50 {
        tokio::task::yield_now().await;
    }
    store.gate.add_permits(1);

    assert!(forgetting.await.unwrap().unwrap());
    discovering.await.unwrap();
    let saves = store.saves.lock().unwrap().clone();
    assert_eq!(saves, [vec![a.device_id.clone()], Vec::new(), vec![b.device_id.clone()]]);
    assert_eq!(store.maximum_concurrent.load(Ordering::SeqCst), 1);
    assert!(!tracker.is_known(&a.device_id).await);
}
