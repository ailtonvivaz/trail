//! Known physical devices as the daemon lists, resolves and forgets them.

use std::sync::Arc;

use serde_json::{Value, json};
use tempfile::TempDir;
use trail_base::{DeviceId, DeviceNamespace, TrailErrorCode};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_daemon_services::{
    FileDeviceOwnershipRegistry, FileDeviceOwnershipRegistryConfiguration, FileKnownDeviceStore,
};
use trail_device::{
    AUTOMATIC_SELECTOR, DeviceDescriptor, DeviceDescriptorInit, DeviceDiscoverySnapshot, DeviceHolder,
    DeviceObservedState, DeviceSelectionScope, DeviceTransport, HostReadinessEvidence, HostReadinessProbe,
    HostReadinessStatus, InMemoryKnownDeviceStore, KnownDevice, KnownDeviceMerge, KnownDeviceMergeInput,
    KnownDeviceMergeResult, KnownDeviceStore, PhysicalDeviceConnection, PhysicalDeviceDiagnostic,
};
use trail_runtime::{DeviceUsageState, SessionClientKind, SessionOwnerRequest};
use trail_session::testing::{FakeIdGenerator, FakeRuntimeClock, FakeSessionAdapter};
use trail_wire::DeviceListContext;

fn phone_id() -> DeviceId {
    DeviceId::new(DeviceNamespace::IosDevice, "iphone-1").unwrap()
}

fn phone() -> DeviceDescriptor {
    let mut init = DeviceDescriptorInit::new(phone_id(), "Test iPhone", "iOS 27.1", DeviceObservedState::Started, 1);
    init.boot_identity = Some("boot-iphone-1".to_owned());
    let connection =
        PhysicalDeviceConnection::new([DeviceTransport::Usb], DeviceTransport::Usb, "iPhone18,1", None, None);
    init.physical_connection = Some(connection.unwrap());
    DeviceDescriptor::new(init).unwrap()
}

fn simulator() -> DeviceDescriptor {
    let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "sim-1").unwrap();
    let mut init = DeviceDescriptorInit::new(device_id, "Test Sim", "iOS 27.0", DeviceObservedState::Started, 1);
    init.boot_identity = Some("boot-sim".to_owned());
    DeviceDescriptor::new(init).unwrap()
}

struct Rig {
    service: Arc<DaemonRuntimeService>,
    physical: Arc<FakeSessionAdapter>,
}

fn rig(
    store: Arc<dyn KnownDeviceStore>,
    physical: Vec<DeviceDescriptor>,
    virtual_devices: Vec<DeviceDescriptor>,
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
    let mut configuration = DaemonRuntimeServiceConfiguration::new("daemon-boot", vec![physical.clone(), simulators]);
    configuration.clock = Arc::new(FakeRuntimeClock::new(0));
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    configuration.known_devices = store;
    Rig { service: DaemonRuntimeService::new(configuration).unwrap(), physical }
}

fn memory() -> Arc<dyn KnownDeviceStore> {
    Arc::new(InMemoryKnownDeviceStore::default())
}

fn listed<'a>(snapshot: &'a DeviceDiscoverySnapshot, device_id: &DeviceId) -> Option<&'a DeviceDescriptor> {
    snapshot.devices.iter().find(|device| &device.device_id == device_id)
}

#[tokio::test]
async fn a_physical_device_that_leaves_stays_listed_disconnected_and_survives_a_daemon_restart() {
    let directory = TempDir::new().unwrap();
    let file_store = || -> Arc<dyn KnownDeviceStore> { Arc::new(FileKnownDeviceStore::new(directory.path())) };
    let first = rig(file_store(), vec![phone()], vec![simulator()]);

    let connected = first.service.discover_devices().await;
    let device = serde_json::to_value(listed(&connected, &phone_id()).unwrap()).unwrap();
    assert_eq!(device["presence"], json!("connected"));
    assert!(listed(&connected, &phone_id()).unwrap().is_known);

    first.physical.set_devices(Vec::new());
    let gone = first.service.discover_devices().await;
    let unplugged = listed(&gone, &phone_id()).unwrap().clone();
    assert_eq!(serde_json::to_value(&unplugged).unwrap()["presence"], json!("disconnected"));
    assert_eq!(unplugged.observed_state, DeviceObservedState::Unavailable);
    assert_eq!(unplugged.diagnostic.as_ref().map(|diagnostic| diagnostic.code.as_str()), Some("device_disconnected"));
    assert_eq!(unplugged.name, "Test iPhone");
    assert!(unplugged.last_seen_milliseconds.is_some());
    assert!(listed(&gone, &simulator().device_id).is_some());

    // A new daemon on the same data folder, the device still unplugged.
    let second = rig(file_store(), Vec::new(), vec![simulator()]);
    let restarted = second.service.discover_devices().await;
    let remembered = listed(&restarted, &phone_id()).unwrap();
    assert_eq!(serde_json::to_value(remembered).unwrap()["presence"], json!("disconnected"));
    assert_eq!(remembered.last_seen_milliseconds, unplugged.last_seen_milliseconds);
}

#[tokio::test]
async fn a_selector_that_resolves_to_a_disconnected_device_fails_device_not_ready() {
    let rig = rig(memory(), vec![phone()], Vec::new());
    rig.service.discover_devices().await;
    rig.physical.set_devices(Vec::new());
    rig.service.discover_devices().await;

    for scope in [DeviceSelectionScope::Started, DeviceSelectionScope::Discovered] {
        let error = rig.service.resolve_device_selector(phone_id().as_str(), scope).await.unwrap_err();
        assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
        assert_eq!(error.detail_value("reason"), Some("disconnected"));
    }
    // Forgetting is the one operation that still finds it.
    assert_eq!(rig.service.resolve_known_device_selector(phone_id().as_str()).await.unwrap(), phone_id());
    // A name selector in the started scope matches nothing: the device is not started.
    rig.service.resolve_device_selector("Test iPhone", DeviceSelectionScope::Started).await.unwrap_err();
}

#[tokio::test]
async fn a_phone_with_passive_wifi_presence_can_be_used_by_exactly_one_trail() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/106
    let folder = TempDir::new().unwrap();
    let daemon = |pid, name: &str| {
        let mut settings = FileDeviceOwnershipRegistryConfiguration::new(folder.path().to_owned(), name.into());
        settings.process_id = pid;
        settings.process_is_alive = Arc::new(|_| true);
        let registry = Arc::new(FileDeviceOwnershipRegistry::new(settings));
        let adapter = FakeSessionAdapter::with_fixtures(
            "fake-ios-device",
            DeviceNamespace::IosDevice,
            vec![phone()],
            None,
            None,
            None,
        );
        let mut configuration = DaemonRuntimeServiceConfiguration::new(name, vec![Arc::new(adapter)]);
        configuration.ownership = registry.clone();
        (DaemonRuntimeService::new(configuration).unwrap(), registry)
    };
    let (first, discovery) = daemon(101, "first");
    let (second, _) = daemon(202, "second");
    let heartbeat = discovery.acquire_heartbeat(&phone_id()).unwrap();
    let snapshot = second.discover_devices().await;
    assert!(second.device_holders(&snapshot).is_empty());
    assert_eq!(second.use_device(&phone_id()).await.unwrap().state, DeviceUsageState::InUse);
    assert_eq!(first.use_device(&phone_id()).await.unwrap_err().code, TrailErrorCode::DeviceInUse);
    assert!(second.release_device(&phone_id()).await);
    heartbeat.release();
}

#[tokio::test]
async fn a_call_that_names_no_device_goes_to_a_phone_only_while_it_is_in_use() {
    let rig = rig(memory(), vec![phone()], vec![simulator()]);
    let chosen = || rig.service.resolve_device_selector(AUTOMATIC_SELECTOR, DeviceSelectionScope::Started);
    let simulator_id = simulator().device_id;
    assert_eq!(chosen().await.unwrap(), simulator_id);

    // A command that names the phone opens it, and that is not using it.
    let owner = SessionOwnerRequest::new(SessionClientKind::Cli, "cli", "screenshot", "c", None).unwrap();
    let opened = rig.service.open_session(&phone_id(), &owner).await.unwrap();
    assert_eq!(chosen().await.unwrap(), simulator_id);
    opened.handle.close();

    rig.service.use_device(&phone_id()).await.unwrap();
    assert_eq!(chosen().await.unwrap_err().code, TrailErrorCode::DeviceAmbiguous);

    assert!(rig.service.release_device(&phone_id()).await);
    assert_eq!(chosen().await.unwrap(), simulator_id);
}

fn record(native_id: &str, name: &str) -> KnownDevice {
    let device_id = DeviceId::new(DeviceNamespace::IosDevice, native_id).unwrap();
    KnownDevice::new(device_id, trail_base::DevicePlatform::Ios, name, "iOS 27", 1, 1)
}

fn merge(present: Vec<DeviceDescriptor>, known: Vec<KnownDevice>, now: i64) -> KnownDeviceMergeResult {
    let present = DeviceDiscoverySnapshot {
        devices: present,
        diagnostics: Vec::new(),
        not_configured: Vec::new(),
        configuration_required: false,
    };
    KnownDeviceMerge::merge(KnownDeviceMergeInput::new(present, known, now))
}

fn unplugged(present: Vec<DeviceDescriptor>, before: &KnownDeviceMergeResult, now: i64) -> KnownDeviceMergeResult {
    let snapshot = DeviceDiscoverySnapshot {
        devices: present,
        diagnostics: Vec::new(),
        not_configured: Vec::new(),
        configuration_required: false,
    };
    let mut input = KnownDeviceMergeInput::new(snapshot, before.known.clone(), now);
    input.previously_present = std::iter::once(phone_id()).collect();
    KnownDeviceMerge::merge(input)
}

#[test]
fn an_untrusted_device_keeps_its_remembered_name_instead_of_the_udid() {
    let udid = "00008150-001A2B3C4D5E6F70";
    let remembered = record(udid, "Ada's iPhone");
    let mut init =
        DeviceDescriptorInit::new(remembered.device_id.clone(), udid, "iOS", DeviceObservedState::Unavailable, 1);
    init.diagnostic = Some(PhysicalDeviceDiagnostic::DeviceUntrusted.diagnostic());
    let connection = PhysicalDeviceConnection::new([DeviceTransport::Usb], DeviceTransport::Usb, "unknown", None, None);
    init.physical_connection = Some(connection.unwrap());
    let untrusted = DeviceDescriptor::new(init).unwrap();

    let merged = merge(vec![untrusted.clone()], vec![remembered], 2);
    assert_eq!(merged.snapshot.devices[0].name, "Ada's iPhone");
    assert_eq!(merged.known[0].name, "Ada's iPhone");
    // Never seen before: nothing to remember, the identifier stays.
    let first = merge(vec![untrusted], Vec::new(), 2);
    assert_eq!(first.snapshot.devices[0].name, udid);
}

#[test]
fn a_disconnected_device_is_not_an_available_device_for_host_readiness() {
    let gone = merge(Vec::new(), vec![record("gone", "Gone")], 2).snapshot.devices;
    let probe = HostReadinessProbe::discovery(
        "ios-device",
        DeviceNamespace::IosDevice,
        &gone,
        HostReadinessEvidence::default(),
    )
    .unwrap();
    assert_eq!(probe.available_device_count, 0);
    assert_eq!(probe.status, HostReadinessStatus::Blocked);
}

#[tokio::test]
async fn forgetting_removes_a_disconnected_device_for_good_and_pushes_the_new_list() {
    let directory = TempDir::new().unwrap();
    let rig = rig(Arc::new(FileKnownDeviceStore::new(directory.path())), vec![phone()], Vec::new());
    rig.service.discover_devices().await;
    rig.physical.set_devices(Vec::new());
    let mut subscription = rig.service.open_device_observation().await;
    assert!(listed(&subscription.initial, &phone_id()).is_some());

    rig.service.forget_device(&phone_id()).await.unwrap();

    let pushed = subscription.updates.next().await.unwrap();
    assert!(listed(&pushed, &phone_id()).is_none());
    drop(subscription);
    assert!(listed(&rig.service.discover_devices().await, &phone_id()).is_none());
    assert!(FileKnownDeviceStore::new(directory.path()).load().await.is_empty());
}

#[tokio::test]
async fn forgetting_a_virtual_device_is_refused_and_an_unlisted_one_is_not_found() {
    let rig = rig(memory(), Vec::new(), vec![simulator()]);
    let refused = rig.service.forget_device(&simulator().device_id).await.unwrap_err();
    assert_eq!(refused.code, TrailErrorCode::InvalidArgument);
    let never_seen = DeviceId::new(DeviceNamespace::IosDevice, "never-seen").unwrap();
    let missing = rig.service.forget_device(&never_seen).await.unwrap_err();
    assert_eq!(missing.code, TrailErrorCode::DeviceNotFound);
}

#[tokio::test]
async fn forgetting_a_connected_device_is_refused_with_reason_connected() {
    let rig = rig(memory(), vec![phone()], Vec::new());
    rig.service.discover_devices().await;
    let error = rig.service.forget_device(&phone_id()).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    assert_eq!(error.message, "Only a disconnected device can be forgotten.");
    assert_eq!(error.detail_value("reason"), Some("connected"));
}

#[tokio::test]
async fn forgetting_a_device_this_daemon_has_a_session_on_is_refused() {
    let rig = rig(memory(), vec![phone()], Vec::new());
    rig.service.discover_devices().await;
    let owner =
        SessionOwnerRequest::new(SessionClientKind::Test, "forget-in-use", "probe", "forget-in-use", None).unwrap();
    rig.service.probe_session(&phone_id(), &owner).await.unwrap();
    let error = rig.service.forget_device(&phone_id()).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DeviceInUseByThisTrail);
}

fn list(
    snapshot: &DeviceDiscoverySnapshot,
    holders: Option<&std::collections::HashMap<DeviceId, DeviceHolder>>,
    stopping: Option<&std::collections::HashSet<DeviceId>>,
) -> Vec<Value> {
    let context = DeviceListContext { screen_readers: None, holders, stopping, usage: None };
    let version = trail_api::ProtocolVersion::CURRENT;
    let response = trail_wire::device_list(snapshot, &context, "c", version).unwrap();
    serde_json::to_value(response).unwrap()["devices"].as_array().unwrap().clone()
}

fn entry<'a>(devices: &'a [Value], device_id: &DeviceId) -> &'a Value {
    devices.iter().find(|device| device["deviceId"] == device_id.as_str()).unwrap()
}

#[test]
fn the_list_carries_the_known_fields_and_the_disconnected_device() {
    let connected = merge(vec![simulator(), phone()], Vec::new(), 10);
    let gone = unplugged(vec![simulator()], &connected, 20);

    let devices = list(&gone.snapshot, None, None);
    let wire = entry(&devices, &phone_id());
    assert_eq!(wire["presence"], "disconnected");
    assert_eq!(wire["known"], true);
    assert_eq!(wire["lastSeenMilliseconds"], 20);
    assert_eq!(wire["lastTransport"], "usb");
    assert_eq!(wire["displayState"], "disconnected");
    assert_eq!(wire.get("physicalConnection"), None);
    let wire_simulator = entry(&devices, &simulator().device_id);
    assert_eq!(wire_simulator["displayState"], "on");
    assert_eq!(wire_simulator.get("presence"), None);
    assert_eq!(wire_simulator["known"], true);

    let holder = DeviceHolder {
        process_id: 1,
        data_home: "/h".to_owned(),
        executable: None,
        build_identity: None,
        since_milliseconds: 1,
    };
    let holders = std::collections::HashMap::from([(phone_id(), holder)]);
    let held = list(&connected.snapshot, Some(&holders), None);
    assert_eq!(entry(&held, &phone_id())["displayState"], "inUseByOtherTrail");
}

#[test]
fn a_device_being_stopped_lists_as_stopping() {
    let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "sim-2").unwrap();
    let init =
        DeviceDescriptorInit::new(device_id.clone(), "Going down", "iOS 27.0", DeviceObservedState::Transitioning, 1);
    let snapshot = merge(vec![DeviceDescriptor::new(init).unwrap()], Vec::new(), 1).snapshot;
    assert_eq!(list(&snapshot, None, None)[0]["displayState"], "starting");
    let stopping = std::collections::HashSet::from([device_id]);
    assert_eq!(list(&snapshot, None, Some(&stopping))[0]["displayState"], "stopping");
}
