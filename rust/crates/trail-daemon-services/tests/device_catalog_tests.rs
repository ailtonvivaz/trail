use std::collections::HashSet;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use tokio::sync::{Semaphore, watch};
use trail_base::{DeviceId, DeviceNamespace, DevicePlatform, TrailErrorCode};
use trail_daemon_services::{DeviceCatalog, DiscoverDevices, ForeignDeviceInventory};
use trail_device::{
    AUTOMATIC_SELECTOR, DeviceDescriptor, DeviceDescriptorInit, DeviceDiscoverySnapshot, DeviceObservedState,
    DeviceReferenceCatalog, DeviceSelectionScope, testing,
};

const SCOPE: DeviceSelectionScope = DeviceSelectionScope::Started;

fn device(native_id: &str, name: &str) -> DeviceDescriptor {
    let device_id = DeviceId::new(DeviceNamespace::IosSimulator, native_id).unwrap();
    let mut init = DeviceDescriptorInit::new(device_id, name, "iOS Test", DeviceObservedState::Started, 1);
    init.boot_identity = Some(format!("boot-{native_id}"));
    DeviceDescriptor::new(init).unwrap()
}

fn owned(devices: &[&DeviceDescriptor]) -> Vec<DeviceDescriptor> {
    devices.iter().map(|device| (*device).clone()).collect()
}

fn discovered(devices: Vec<DeviceDescriptor>) -> DeviceDiscoverySnapshot {
    DeviceDiscoverySnapshot {
        devices,
        diagnostics: Vec::new(),
        not_configured: Vec::new(),
        configuration_required: false,
    }
}

/// Discovery that holds every call until the test lets it through, and counts them.
#[derive(Clone)]
struct Gate {
    arrived: Arc<watch::Sender<u64>>,
    open: Arc<Semaphore>,
}

impl Gate {
    fn new() -> Self {
        Self { arrived: Arc::new(watch::Sender::new(0)), open: Arc::new(Semaphore::new(0)) }
    }

    fn discover(&self, answer: DeviceDiscoverySnapshot) -> DiscoverDevices {
        let gate = self.clone();
        Arc::new(move || {
            let (gate, answer) = (gate.clone(), answer.clone());
            Box::pin(async move {
                gate.arrived.send_modify(|count| *count += 1);
                gate.open.acquire().await.unwrap().forget();
                answer
            })
        })
    }

    async fn wait_for_arrivals(&self, count: u64) {
        self.arrived.subscribe().wait_for(|arrived| *arrived >= count).await.unwrap();
    }

    fn open(&self) {
        self.open.add_permits(100);
    }
}

/// Discovery over devices the test replaces.
#[derive(Clone, Default)]
struct Resident {
    devices: Arc<Mutex<Vec<DeviceDescriptor>>>,
    count: Arc<AtomicU64>,
}

impl Resident {
    fn replace(&self, devices: &[&DeviceDescriptor]) {
        *self.devices.lock().unwrap() = owned(devices);
    }

    fn catalog(&self) -> DeviceCatalog {
        let resident = self.clone();
        DeviceCatalog::new(Arc::new(move || {
            resident.count.fetch_add(1, Ordering::SeqCst);
            let devices = resident.devices.lock().unwrap().clone();
            Box::pin(async move { discovered(devices) })
        }))
    }
}

#[tokio::test]
async fn concurrent_callers_share_one_physical_discovery_and_explicit_listing_refreshes() {
    let answer = discovered(vec![device("one", "iPhone 17")]);
    let gate = Gate::new();
    let catalog = Arc::new(DeviceCatalog::new(gate.discover(answer.clone())));

    let first = tokio::spawn({
        let catalog = catalog.clone();
        async move { catalog.snapshot(false).await }
    });
    gate.wait_for_arrivals(1).await;
    let second = tokio::spawn({
        let catalog = catalog.clone();
        async move { catalog.snapshot(false).await }
    });
    tokio::task::yield_now().await;
    assert_eq!(*gate.arrived.borrow(), 1);
    gate.open();
    assert_eq!(first.await.unwrap(), answer);
    assert_eq!(second.await.unwrap(), answer);
    assert_eq!(catalog.discovery_count(), 1);

    catalog.snapshot(false).await;
    assert_eq!(catalog.discovery_count(), 1);
    catalog.snapshot(true).await;
    assert_eq!(catalog.discovery_count(), 2);
    catalog.invalidate();
    catalog.snapshot(false).await;
    assert_eq!(catalog.discovery_count(), 3);
}

#[tokio::test]
async fn invalidation_never_hands_a_waiting_caller_a_cancelled_empty_discovery() {
    let answer = discovered(vec![device("one", "iPhone Duo")]);
    let gate = Gate::new();
    let catalog = Arc::new(DeviceCatalog::new(gate.discover(answer.clone())));
    let listing = || {
        let catalog = catalog.clone();
        tokio::spawn(async move { catalog.snapshot(true).await })
    };

    // Two device starts finish together: each invalidates, then lists.
    catalog.invalidate();
    let first = listing();
    gate.wait_for_arrivals(1).await;
    catalog.invalidate();
    let second = listing();
    gate.wait_for_arrivals(2).await;
    gate.open();

    assert_eq!(first.await.unwrap(), answer);
    assert_eq!(second.await.unwrap(), answer);
}

#[tokio::test]
async fn canonical_short_name_platform_and_automatic_selectors_resolve_server_side() {
    let only = device("only", "iPhone 17");
    let resident = Resident::default();
    resident.replace(&[&only]);
    let catalog = resident.catalog();
    let reference =
        DeviceReferenceCatalog::default().references(std::slice::from_ref(&only)).unwrap()[&only.device_id].clone();

    let selectors = [only.device_id.as_str(), &reference[..4], only.name.as_str(), "ios", AUTOMATIC_SELECTOR];
    for selector in selectors {
        assert_eq!(catalog.resolve(selector, SCOPE).await.unwrap(), only, "{selector}");
    }
}

#[tokio::test]
async fn known_devices_remain_resident_and_resolve_without_rediscovery() {
    let hot = device("hot", "iPhone Hot");
    let resident = Resident::default();
    resident.replace(&[&hot]);
    let catalog = resident.catalog();

    catalog.snapshot(false).await;
    for _ in 0..100 {
        assert_eq!(catalog.resolve(hot.device_id.as_str(), SCOPE).await.unwrap(), hot);
    }

    assert_eq!(resident.count.load(Ordering::SeqCst), 1);
    assert_eq!(catalog.discovery_count(), 1);
}

#[tokio::test]
async fn two_clients_keep_independent_defaults_through_overrides_and_disconnection() {
    let a = device("a", "First");
    let b = device("b", "Second");
    let resident = Resident::default();
    resident.replace(&[&a]);
    let catalog = resident.catalog();
    let first = "@session:cli-first:@started";
    let second = "@session:mcp-second:Second";

    assert_eq!(catalog.resolve(first, SCOPE).await.unwrap(), a);
    resident.replace(&[&a, &b]);
    catalog.invalidate();
    assert_eq!(catalog.resolve(second, SCOPE).await.unwrap(), b);
    let ambiguous = catalog.resolve("@session:third:@started", SCOPE).await.unwrap_err();
    assert_eq!(ambiguous.code, TrailErrorCode::DeviceAmbiguous, "a new task needs an unambiguous default");
    assert_eq!(catalog.resolve(first, SCOPE).await.unwrap(), a);
    assert_eq!(catalog.resolve(b.device_id.as_str(), SCOPE).await.unwrap(), b);
    assert_eq!(catalog.resolve(first, SCOPE).await.unwrap(), a);

    resident.replace(&[&b]);
    catalog.invalidate();
    let gone = catalog.resolve(first, SCOPE).await.unwrap_err();
    assert_eq!(gone.code, TrailErrorCode::DeviceNotFound, "the client does not follow the remaining device");
    assert!(format!("{gone:?}").contains(a.device_id.as_str()));
    assert_eq!(catalog.resolve(second, SCOPE).await.unwrap(), b);
    resident.replace(&[&a, &b]);
    catalog.invalidate();
    assert_eq!(catalog.resolve(first, SCOPE).await.unwrap(), a);
}

#[tokio::test]
async fn a_replacement_with_the_same_name_and_platform_cannot_inherit_a_binding() {
    let original = device("a", "Phone");
    let replacement = device("b", "Phone");
    let resident = Resident::default();
    let catalog = resident.catalog();
    assert!(catalog.resolve("@session:one:@started", SCOPE).await.is_err());

    let defaults = ["@session:one:@started", "@session:two:Phone", "@session:three:ios"];
    resident.replace(&[&original]);
    catalog.invalidate();
    for selector in defaults {
        assert_eq!(catalog.resolve(selector, SCOPE).await.unwrap(), original);
    }
    resident.replace(&[&replacement]);
    catalog.invalidate();
    for selector in defaults {
        let refused = catalog.resolve(selector, SCOPE).await.unwrap_err();
        assert_eq!(refused.code, TrailErrorCode::DeviceNotFound, "a replacement inherited the binding");
    }
    assert_eq!(catalog.resolve("Phone", SCOPE).await.unwrap(), replacement);
}

/// The devices of another process, listed only when they are asked for.
#[derive(Default)]
struct Foreign {
    listed: Mutex<Option<Vec<DeviceDescriptor>>>,
    actual: Vec<DeviceDescriptor>,
    refreshes: AtomicU64,
    in_use: Mutex<HashSet<DeviceId>>,
}

#[async_trait]
impl ForeignDeviceInventory for Foreign {
    fn platform(&self) -> DevicePlatform {
        DevicePlatform::Ios
    }

    fn current(&self) -> Option<Vec<DeviceDescriptor>> {
        self.listed.lock().unwrap().clone()
    }

    async fn refresh(&self) -> Vec<DeviceDescriptor> {
        self.refreshes.fetch_add(1, Ordering::SeqCst);
        *self.listed.lock().unwrap() = Some(self.actual.clone());
        self.actual.clone()
    }

    fn in_use(&self) -> HashSet<DeviceId> {
        self.in_use.lock().unwrap().clone()
    }
}

fn emulator(native_id: &str, name: &str) -> DeviceDescriptor {
    let device_id = DeviceId::new(DeviceNamespace::AndroidEmulator, native_id).unwrap();
    let mut init = DeviceDescriptorInit::new(device_id, name, "Android Test", DeviceObservedState::Started, 1);
    init.boot_identity = Some(format!("boot-{native_id}"));
    DeviceDescriptor::new(init).unwrap()
}

#[tokio::test]
async fn a_canonical_id_asks_only_the_side_that_can_have_it() {
    let (phone, pixel) = (device("one", "iPhone 17"), emulator("two", "Pixel"));
    let resident = Resident::default();
    resident.replace(&[&pixel]);
    let foreign = Arc::new(Foreign { actual: vec![phone.clone()], ..Foreign::default() });
    let catalog = resident.catalog().choosing_among(Some(foreign.clone()));

    assert_eq!(catalog.resolve(pixel.device_id.as_str(), SCOPE).await.unwrap(), pixel);
    assert_eq!(foreign.refreshes.load(Ordering::SeqCst), 0);
    assert_eq!(resident.count.load(Ordering::SeqCst), 1);
    assert_eq!(catalog.resolve(phone.device_id.as_str(), SCOPE).await.unwrap(), phone);
    assert_eq!(foreign.refreshes.load(Ordering::SeqCst), 1);
    assert_eq!(resident.count.load(Ordering::SeqCst), 1);
    // A list never carries them.
    assert_eq!(catalog.snapshot(false).await.devices, owned(&[&pixel]));
}

#[tokio::test]
async fn a_name_and_the_sole_started_device_are_chosen_among_both_sides() {
    let (phone, pixel) = (device("one", "iPhone 17"), emulator("two", "Pixel"));
    let resident = Resident::default();
    let foreign = Arc::new(Foreign { actual: vec![phone.clone()], ..Foreign::default() });
    let catalog = resident.catalog().choosing_among(Some(foreign.clone()));

    let session = "@session:client:@started";
    assert_eq!(catalog.resolve(session, SCOPE).await.unwrap(), phone);
    assert_eq!(catalog.resolve("iPhone 17", SCOPE).await.unwrap(), phone);
    resident.replace(&[&pixel]);
    assert_eq!(catalog.resolve("Pixel", SCOPE).await.unwrap(), pixel);
    let error = catalog.resolve(AUTOMATIC_SELECTOR, SCOPE).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DeviceAmbiguous);
    // The client keeps the device it was given.
    assert_eq!(catalog.resolve(session, SCOPE).await.unwrap(), phone);
}

#[tokio::test]
async fn a_phone_becomes_a_choice_the_moment_somebody_asks_for_it_on_either_side() {
    let started = DeviceObservedState::Started;
    let pixel = testing::device(DeviceNamespace::AndroidDevice, "TESTSERIAL01", "Pixel 9", started);
    let iphone = testing::device(DeviceNamespace::IosDevice, "one", "Test iPhone", started);
    let resident = Resident::default();
    resident.replace(&[&pixel]);
    let foreign = Arc::new(Foreign { actual: vec![iphone.clone()], ..Foreign::default() });
    let own_use: Arc<Mutex<HashSet<DeviceId>>> = Arc::default();
    let catalog = resident.catalog().choosing_among(Some(foreign.clone())).knowing_use({
        let own_use = own_use.clone();
        Arc::new(move || own_use.lock().unwrap().clone())
    });

    let refused = catalog.resolve(AUTOMATIC_SELECTOR, SCOPE).await.unwrap_err();
    assert_eq!((refused.code, refused.detail_value("reason")), (TrailErrorCode::DeviceNotFound, Some("not_in_use")));

    own_use.lock().unwrap().insert(pixel.device_id.clone());
    assert_eq!(catalog.resolve(AUTOMATIC_SELECTOR, SCOPE).await.unwrap(), pixel);
    own_use.lock().unwrap().clear();
    foreign.in_use.lock().unwrap().insert(iphone.device_id.clone());
    assert_eq!(catalog.resolve(AUTOMATIC_SELECTOR, SCOPE).await.unwrap(), iphone);
}
