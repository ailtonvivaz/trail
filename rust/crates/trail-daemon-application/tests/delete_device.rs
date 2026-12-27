//! Deleting a virtual device in the daemon.

use std::path::Path;
use std::sync::Arc;

use tempfile::TempDir;
use trail_base::{DeviceId, DeviceNamespace, TrailErrorCode};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_daemon_services::{FileDeviceOwnershipRegistry, FileDeviceOwnershipRegistryConfiguration};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState, DeviceOwnershipRegistry, DeviceTransport,
    PhysicalDeviceConnection,
};
use trail_session::testing::{FakeIdGenerator, FakeRuntimeClock, FakeSessionAdapter, FakeSessionStage};

fn simulator(state: DeviceObservedState) -> DeviceDescriptor {
    let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "4C6A71AA-C208-467E-88F1-306E0BF46F65").unwrap();
    let mut init = DeviceDescriptorInit::new(device_id, "Test Sim", "iOS 27.0", state, 1);
    init.boot_identity = (state == DeviceObservedState::Started).then(|| "boot-sim".to_owned());
    DeviceDescriptor::new(init).unwrap()
}

fn phone() -> DeviceDescriptor {
    let device_id = DeviceId::new(DeviceNamespace::IosDevice, "iphone-1").unwrap();
    let mut init = DeviceDescriptorInit::new(device_id, "Test iPhone", "iOS 27.1", DeviceObservedState::Started, 1);
    init.boot_identity = Some("boot-iphone".to_owned());
    let connection =
        PhysicalDeviceConnection::new([DeviceTransport::Usb], DeviceTransport::Usb, "iPhone18,1", None, None);
    init.physical_connection = Some(connection.unwrap());
    DeviceDescriptor::new(init).unwrap()
}

struct Rig {
    service: Arc<DaemonRuntimeService>,
    simulators: Arc<FakeSessionAdapter>,
}

fn rig(
    virtual_devices: Vec<DeviceDescriptor>,
    physical: Vec<DeviceDescriptor>,
    ownership: Option<Arc<dyn DeviceOwnershipRegistry>>,
) -> Rig {
    let physical = Arc::new(FakeSessionAdapter::with_fixtures(
        "fake-ios-device",
        DeviceNamespace::IosDevice,
        physical,
        None,
        None,
        None,
    ));
    let simulators = Arc::new(FakeSessionAdapter::new(virtual_devices));
    let mut configuration = DaemonRuntimeServiceConfiguration::new("daemon-delete", vec![physical, simulators.clone()]);
    configuration.clock = Arc::new(FakeRuntimeClock::new(0));
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    if let Some(ownership) = ownership {
        configuration.ownership = ownership;
    }
    Rig { service: DaemonRuntimeService::new(configuration).unwrap(), simulators }
}

async fn lists(service: &DaemonRuntimeService, device_id: &DeviceId) -> bool {
    service.discover_devices().await.devices.iter().any(|device| &device.device_id == device_id)
}

#[tokio::test]
async fn a_device_that_is_off_is_deleted_and_leaves_the_list() {
    let simulator = simulator(DeviceObservedState::Stopped);
    let rig = rig(vec![simulator.clone()], Vec::new(), None);
    rig.service.discover_devices().await;

    rig.service.delete_device(&simulator.device_id).await.unwrap();

    assert_eq!(rig.simulators.deleted_devices(), std::slice::from_ref(&simulator.device_id));
    assert!(!lists(&rig.service, &simulator.device_id).await);
}

#[tokio::test]
async fn a_device_that_is_on_is_stopped_first_then_deleted() {
    let simulator = simulator(DeviceObservedState::Started);
    let rig = rig(vec![simulator.clone()], Vec::new(), None);
    rig.service.discover_devices().await;

    rig.service.delete_device(&simulator.device_id).await.unwrap();

    let stopped =
        rig.simulators.recorded_events().iter().any(|event| {
            event.stage == FakeSessionStage::Stop && event.device_id.as_ref() == Some(&simulator.device_id)
        });
    assert!(stopped);
    assert_eq!(rig.simulators.deleted_devices(), std::slice::from_ref(&simulator.device_id));
    assert!(!lists(&rig.service, &simulator.device_id).await);
}

#[tokio::test]
async fn a_physical_device_is_refused_with_invalid_argument_and_stays() {
    let phone = phone();
    let rig = rig(Vec::new(), vec![phone.clone()], None);
    rig.service.discover_devices().await;
    let error = rig.service.delete_device(&phone.device_id).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    assert_eq!(error.detail_value("environment"), Some("physical"));
    assert!(lists(&rig.service, &phone.device_id).await);
}

#[tokio::test]
async fn an_unlisted_device_is_not_found() {
    let rig = rig(Vec::new(), Vec::new(), None);
    let never_seen = DeviceId::new(DeviceNamespace::IosSimulator, "never-seen").unwrap();
    let error = rig.service.delete_device(&never_seen).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DeviceNotFound);
}

/// The data folder of one Trail, as this system writes an absolute path.
fn home(name: &str) -> String {
    std::path::absolute(format!("/homes/{name}")).unwrap().to_string_lossy().into_owned()
}

fn registry(folder: &Path, process_id: i32, home: &str) -> Arc<FileDeviceOwnershipRegistry> {
    let mut configuration = FileDeviceOwnershipRegistryConfiguration::new(folder.to_owned(), home.into());
    configuration.executable = Some(format!("/w/{home}/traild").into());
    configuration.build_identity = Some("uuid:this-build".to_owned());
    configuration.process_id = process_id;
    configuration.process_is_alive = Arc::new(|_| true);
    Arc::new(FileDeviceOwnershipRegistry::new(configuration))
}

#[tokio::test]
async fn a_device_another_trail_holds_is_refused_with_device_in_use_and_nothing_is_deleted() {
    let folder = TempDir::new().unwrap();
    let simulator = simulator(DeviceObservedState::Started);
    let other = registry(folder.path(), 101, home("other").as_str());
    let held = other.acquire(&simulator.device_id).unwrap();
    let rig = rig(vec![simulator.clone()], Vec::new(), Some(registry(folder.path(), 202, home("this").as_str())));
    rig.service.discover_devices().await;

    let error = rig.service.delete_device(&simulator.device_id).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::DeviceInUse);
    assert_eq!(error.detail_value("holderDataHome"), Some(home("other").as_str()));
    assert!(rig.simulators.deleted_devices().is_empty());
    held.release();
}
