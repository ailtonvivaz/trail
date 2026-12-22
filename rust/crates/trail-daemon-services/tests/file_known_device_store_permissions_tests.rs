#![cfg(unix)]

use std::os::unix::fs::PermissionsExt;
use std::path::Path;

use tempfile::TempDir;
use trail_base::{DeviceId, DeviceNamespace, DevicePlatform};
use trail_daemon_services::FileKnownDeviceStore;
use trail_device::{DeviceTransport, KnownDevice, KnownDeviceStore};

fn mode(path: &Path) -> u32 {
    std::fs::metadata(path).unwrap().permissions().mode() & 0o777
}

#[tokio::test]
async fn the_known_devices_file_is_0600_inside_a_0700_directory() {
    let directory = TempDir::new().unwrap();
    let store = FileKnownDeviceStore::new(directory.path());
    let device_id = DeviceId::new(DeviceNamespace::IosDevice, "abc").unwrap();
    let mut device = KnownDevice::new(device_id, DevicePlatform::Ios, "Phone", "iOS 27", 1, 2);
    device.hardware_model = Some("iPhone18,1".to_owned());
    device.last_transport = Some(DeviceTransport::Usb);

    store.save(vec![device]).await.unwrap();

    assert_eq!(mode(store.file()), 0o600);
    assert_eq!(mode(store.file().parent().unwrap()), 0o700);
}
