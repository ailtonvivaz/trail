//! The daemon's microphone: which Session lease holds a source, what releases it, and the Trail
//! Microphone driver.

use std::collections::{BTreeSet, HashSet};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use tokio_util::sync::CancellationToken;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{DeviceId, DeviceNamespace, EventStream, TrailErrorCode, TrailResult};
use trail_daemon_application::{
    DaemonApplication, DaemonApplicationConfiguration, DaemonMicrophoneDriverAction, DaemonMicrophoneDriverControlling,
    DaemonMicrophoneDriverSimulator, DaemonMicrophoneDriverStatus,
};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceHolder, DeviceObservedState, DeviceOwnership,
    DeviceOwnershipRegistry, UnsharedDeviceOwnershipRegistry,
};
use trail_runtime::{SessionClientKind, SessionOwnerRequest};
use trail_session::DeviceSessionAccess;
use trail_session::testing::{FakeIdGenerator, FakeSessionAdapter, FakeSessionStage};
use trail_tools::{MicrophoneEventSink, MicrophoneProvider, MicrophoneProviderEvent, MicrophoneSelection};

const APP: &str = "com.example.app";

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

struct Provider {
    permission: &'static str,
    sources: Vec<&'static str>,
    callback: Mutex<Option<MicrophoneEventSink>>,
}

impl Provider {
    fn new(permission: &'static str, sources: &[&'static str]) -> Arc<Self> {
        Arc::new(Self { permission, sources: sources.to_vec(), callback: Mutex::default() })
    }

    fn emit(&self, event: MicrophoneProviderEvent) {
        let callback = lock(&self.callback).clone().unwrap();
        callback(event);
    }
}

#[async_trait]
impl MicrophoneProvider for Provider {
    fn permission(&self) -> String {
        self.permission.to_owned()
    }

    fn supported_sources(&self, _device_id: &DeviceId) -> Vec<String> {
        self.sources.iter().map(|source| (*source).to_owned()).collect()
    }

    async fn set(
        &self,
        _selection: &MicrophoneSelection,
        _access: &DeviceSessionAccess,
        _cancelled: &CancellationToken,
        on_event: MicrophoneEventSink,
    ) -> TrailResult<()> {
        *lock(&self.callback) = Some(on_event);
        Ok(())
    }

    async fn stop(&self, _device_id: &DeviceId) -> TrailResult<()> {
        Ok(())
    }
}

#[derive(Default)]
struct Driver {
    current: Mutex<Option<DaemonMicrophoneDriverStatus>>,
    calls: Mutex<Vec<&'static str>>,
    /// UDIDs of the simulators that booted before Core Audio last restarted.
    silenced: HashSet<String>,
    /// Devices that open while the administrator prompt is up.
    during_install: Mutex<Option<Box<dyn FnOnce() + Send>>>,
}

impl Driver {
    fn silencing(udids: &[&str]) -> Arc<Self> {
        Arc::new(Self { silenced: udids.iter().map(|udid| (*udid).to_owned()).collect(), ..Self::default() })
    }
}

#[async_trait]
impl DaemonMicrophoneDriverControlling for Driver {
    async fn status(&self) -> DaemonMicrophoneDriverStatus {
        lock(&self.current).unwrap_or(DaemonMicrophoneDriverStatus::Missing)
    }

    async fn install(&self) -> TrailResult<DaemonMicrophoneDriverStatus> {
        let during = lock(&self.during_install).take();
        if let Some(during) = during {
            during();
        }
        lock(&self.calls).push("install");
        *lock(&self.current) = Some(DaemonMicrophoneDriverStatus::Installed);
        Ok(DaemonMicrophoneDriverStatus::Installed)
    }

    async fn remove(&self) -> TrailResult<DaemonMicrophoneDriverStatus> {
        lock(&self.calls).push("remove");
        *lock(&self.current) = Some(DaemonMicrophoneDriverStatus::Missing);
        Ok(DaemonMicrophoneDriverStatus::Missing)
    }

    fn simulators_without_sound(&self, udids: &HashSet<String>) -> HashSet<String> {
        self.silenced.intersection(udids).cloned().collect()
    }
}

/// A registry that finds every device held by another Trail.
#[derive(Default)]
struct HeldElsewhere(UnsharedDeviceOwnershipRegistry);

#[async_trait]
impl DeviceOwnershipRegistry for HeldElsewhere {
    fn acquire(&self, device_id: &DeviceId) -> TrailResult<Box<dyn DeviceOwnership>> {
        self.0.acquire(device_id)
    }

    fn owned_devices(&self) -> EventStream<BTreeSet<DeviceId>> {
        self.0.owned_devices()
    }

    fn foreign_holder(&self, _device_id: &DeviceId) -> Option<DeviceHolder> {
        Some(DeviceHolder {
            process_id: 101,
            data_home: "/Users/dev/other".to_owned(),
            executable: None,
            build_identity: None,
            since_milliseconds: 1,
        })
    }

    async fn request_release(&self, device_id: &DeviceId, timeout: u64) -> TrailResult<Option<DeviceHolder>> {
        self.0.request_release(device_id, timeout).await
    }

    fn watch_release_requests(&self, release: trail_device::ReleaseRequestHandler) {
        self.0.watch_release_requests(release);
    }

    fn report_release_phase(&self, device_id: &DeviceId, phase: trail_device::DeviceReleasePhase) {
        self.0.report_release_phase(device_id, phase);
    }

    fn stop_watching(&self) {
        self.0.stop_watching();
    }
}

fn simulator(udid: &str, name: &str, state: DeviceObservedState) -> DeviceDescriptor {
    let id = DeviceId::new(DeviceNamespace::IosSimulator, udid).unwrap();
    let mut device = DeviceDescriptorInit::new(id, name, "iOS", state, 1);
    device.boot_identity = (state == DeviceObservedState::Started).then(|| format!("boot-{udid}"));
    DeviceDescriptor::new(device).unwrap()
}

fn device() -> DeviceDescriptor {
    simulator("SIMULATOR", "Simulator", DeviceObservedState::Started)
}

struct Fixture {
    device_id: DeviceId,
    adapter: Arc<FakeSessionAdapter>,
    application: Arc<DaemonApplication>,
    directory: tempfile::TempDir,
}

struct Parts {
    devices: Vec<DeviceDescriptor>,
    provider: Option<Arc<Provider>>,
    driver: Option<Arc<Driver>>,
    ownership: Option<Arc<dyn DeviceOwnershipRegistry>>,
}

impl Default for Parts {
    fn default() -> Self {
        Self {
            devices: vec![device()],
            provider: Some(Provider::new("notDetermined", &["silence", "speech"])),
            driver: None,
            ownership: None,
        }
    }
}

impl Fixture {
    fn new() -> Self {
        Self::with(Parts::default())
    }

    fn with(parts: Parts) -> Self {
        let adapter = Arc::new(FakeSessionAdapter::new(parts.devices));
        let clock = Arc::new(FakeRuntimeClock::new(1_000));
        let mut configuration = DaemonRuntimeServiceConfiguration::new("boot", vec![adapter.clone()]);
        configuration.clock = clock.clone();
        configuration.id_generator = Arc::new(FakeIdGenerator::new());
        if let Some(ownership) = parts.ownership {
            configuration.ownership = ownership;
        }
        let runtime = DaemonRuntimeService::new(configuration).unwrap();
        let directory = tempfile::tempdir().unwrap();
        let mut configuration =
            DaemonApplicationConfiguration::new(runtime, directory.path().join("data"), directory.path().join("cache"));
        configuration.stream_clock = clock;
        configuration.microphone_provider = parts.provider.map(|provider| provider as Arc<dyn MicrophoneProvider>);
        configuration.microphone_driver =
            parts.driver.map(|driver| driver as Arc<dyn DaemonMicrophoneDriverControlling>);
        let application = DaemonApplication::new(configuration);
        Self { device_id: device().device_id, adapter, application, directory }
    }

    fn owners(&self) -> Vec<SessionClientKind> {
        let snapshots = self.application.session_snapshots().unwrap();
        snapshots.into_iter().flat_map(|session| session.owners).map(|owner| owner.client_kind).collect()
    }

    fn lifecycle(&self) -> Vec<DeviceId> {
        self.adapter
            .recorded_events()
            .into_iter()
            .filter(|event| matches!(event.stage, FakeSessionStage::Start | FakeSessionStage::Stop))
            .filter_map(|event| event.device_id)
            .collect()
    }

    async fn finish(self) {
        self.application.begin_shutdown().await;
    }
}

fn owner(kind: SessionClientKind, instance: &str) -> SessionOwnerRequest {
    SessionOwnerRequest::new(kind, instance, "set", "c1", None).unwrap()
}

fn cli() -> SessionOwnerRequest {
    owner(SessionClientKind::Cli, "one")
}

fn speech() -> MicrophoneSelection {
    let mut selection = MicrophoneSelection::of("speech", Some(APP));
    selection.text = Some("Hello".to_owned());
    selection
}

fn off() -> MicrophoneSelection {
    MicrophoneSelection::of("off", None)
}

#[tokio::test]
async fn an_input_changed_outside_trail_releases_the_daemon_lease() {
    let provider = Provider::new("managedBySimulator", &["host"]);
    let fixture = Fixture::with(Parts { provider: Some(provider.clone()), ..Parts::default() });
    let host = MicrophoneSelection::of("host", Some(APP));
    fixture.application.set_microphone(&fixture.device_id, host, &cli()).await.unwrap();
    assert_eq!(fixture.owners(), [SessionClientKind::Daemon]);

    let mut leases = fixture.application.runtime().lease_changes().changes();
    provider.emit(MicrophoneProviderEvent::Failed);
    while !fixture.owners().is_empty() {
        leases.next().await.unwrap();
    }
    let state = fixture.application.microphone(&fixture.device_id, &cli()).await.unwrap();
    assert_eq!(state.source, "off");
    fixture.finish().await;
}

#[tokio::test]
async fn the_provider_keeps_only_a_daemon_lease_until_the_simulator_stops() {
    let fixture = Fixture::new();
    fixture.application.set_microphone(&fixture.device_id, speech(), &cli()).await.unwrap();
    assert_eq!(fixture.owners(), [SessionClientKind::Daemon]);
    fixture.application.stop_device(&fixture.device_id).await.unwrap();
    let reset = fixture.application.microphone_changes(&fixture.device_id).next().await.unwrap();
    assert_eq!(reset.source, "off");
    assert_eq!(reset.application_id, None);
    assert_eq!(fixture.owners(), []);
    fixture.finish().await;
}

#[tokio::test]
async fn turning_the_simulation_off_releases_the_retained_lease() {
    let fixture = Fixture::new();
    fixture.application.set_microphone(&fixture.device_id, speech(), &cli()).await.unwrap();
    let state = fixture.application.set_microphone(&fixture.device_id, off(), &cli()).await.unwrap();
    assert_eq!(state.source, "off");
    assert_eq!(state.application_id, None);
    assert_eq!(fixture.owners(), []);
    fixture.finish().await;
}

#[tokio::test]
async fn changing_a_source_still_checks_the_second_agents_control_reservation() {
    let fixture = Fixture::new();
    let agent = owner(SessionClientKind::Cli, "one");
    let previous = fixture.application.set_microphone(&fixture.device_id, speech(), &agent).await.unwrap();
    let silence = MicrophoneSelection::of("silence", None);
    let other = owner(SessionClientKind::Mcp, "two");
    let error = fixture.application.set_microphone(&fixture.device_id, silence, &other).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DeviceControlConflict);
    let state = fixture.application.microphone_changes(&fixture.device_id).next().await.unwrap();
    assert_eq!(state, previous);
    fixture.finish().await;
}

#[tokio::test]
async fn a_rejected_first_selection_releases_both_leases() {
    let fixture = Fixture::new();
    let empty = MicrophoneSelection::of("speech", None);
    let error = fixture.application.set_microphone(&fixture.device_id, empty, &cli()).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    assert_eq!(fixture.owners(), []);
    fixture.finish().await;
}

#[tokio::test]
async fn a_physical_device_reports_unsupported_without_acquiring_a_session() {
    for namespace in [DeviceNamespace::IosDevice, DeviceNamespace::AndroidDevice] {
        let fixture = Fixture::new();
        let physical = DeviceId::new(namespace, "TESTSERIAL01").unwrap();
        let state = fixture.application.microphone(&physical, &cli()).await.unwrap();
        assert_eq!(state.source, "unsupported");
        assert_eq!(state.unsupported_reason.as_deref(), Some("physicalDevice"));
        assert!(fixture.application.session_snapshots().unwrap().is_empty());
        fixture.finish().await;
    }
}

#[tokio::test]
async fn a_host_without_a_provider_offers_no_source_and_refuses_one() {
    let fixture = Fixture::with(Parts { provider: None, ..Parts::default() });
    let state = fixture.application.microphone(&fixture.device_id, &cli()).await.unwrap();
    assert!(state.supported_sources.is_empty());
    let error = fixture.application.set_microphone(&fixture.device_id, speech(), &cli()).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert!(fixture.application.session_snapshots().unwrap().is_empty());
    fixture.finish().await;
}

#[tokio::test]
async fn the_driver_is_read_without_a_device_session_and_changed_on_request() {
    let driver = Driver::silencing(&[]);
    let fixture = Fixture::with(Parts { driver: Some(driver.clone()), ..Parts::default() });
    let application = fixture.application.clone();
    let status = async || application.microphone_driver_status().await.unwrap().status;
    assert_eq!(status().await, DaemonMicrophoneDriverStatus::Missing);
    let installed = application.change_microphone_driver(DaemonMicrophoneDriverAction::Install, false, None).await;
    assert_eq!(installed.unwrap().status, DaemonMicrophoneDriverStatus::Installed);
    assert_eq!(status().await, DaemonMicrophoneDriverStatus::Installed);
    let removed = application.change_microphone_driver(DaemonMicrophoneDriverAction::Remove, false, None).await;
    assert_eq!(removed.unwrap().status, DaemonMicrophoneDriverStatus::Missing);
    assert_eq!(*lock(&driver.calls), ["install", "remove"]);
    assert!(application.session_snapshots().unwrap().is_empty());
    fixture.finish().await;
}

#[tokio::test]
async fn a_simulator_that_opens_while_the_driver_prompt_is_up_is_reported_but_never_restarted() {
    for explicit_confirmation in [true, false] {
        let other = simulator("OTHER", "Simulator", DeviceObservedState::Started);
        let driver = Driver::silencing(&["OTHER"]);
        let fixture = Fixture::with(Parts { driver: Some(driver.clone()), ..Parts::default() });
        let (adapter, devices) = (fixture.adapter.clone(), vec![device(), other.clone()]);
        *lock(&driver.during_install) = Some(Box::new(move || adapter.set_devices(devices)));
        let confirmed = [fixture.device_id.as_str().to_owned()];
        let report = fixture
            .application
            .change_microphone_driver(
                DaemonMicrophoneDriverAction::Install,
                true,
                explicit_confirmation.then_some(&confirmed[..]),
            )
            .await
            .unwrap();
        let silenced: Vec<DeviceId> =
            report.simulators_without_sound.into_iter().map(|simulator| simulator.device_id).collect();
        assert_eq!(silenced, [other.device_id]);
        assert_eq!(fixture.lifecycle(), []);
        fixture.finish().await;
    }
}

#[tokio::test]
async fn a_stale_confirmation_stops_before_asking_for_a_password() {
    let driver = Driver::silencing(&[]);
    let fixture = Fixture::with(Parts { driver: Some(driver.clone()), ..Parts::default() });
    for restart in [true, false] {
        let error = fixture
            .application
            .change_microphone_driver(DaemonMicrophoneDriverAction::Install, restart, Some(&[]))
            .await
            .unwrap_err();
        assert_eq!(error.code, TrailErrorCode::ConfirmationRequired);
    }
    assert!(lock(&driver.calls).is_empty());
    fixture.finish().await;
}

#[tokio::test]
async fn a_simulator_another_trail_holds_blocks_the_driver_change() {
    let driver = Driver::silencing(&[]);
    let fixture = Fixture::with(Parts {
        driver: Some(driver.clone()),
        ownership: Some(Arc::new(HeldElsewhere::default())),
        ..Parts::default()
    });
    let error = fixture
        .application
        .change_microphone_driver(DaemonMicrophoneDriverAction::Install, true, None)
        .await
        .unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DeviceInUse);
    assert!(lock(&driver.calls).is_empty());
    fixture.finish().await;
}

#[tokio::test]
async fn the_driver_lists_open_simulators_and_restarts_only_those_without_sound() {
    let silent = simulator("SILENT", "iPhone A", DeviceObservedState::Started);
    let fine = simulator("FINE", "iPhone B", DeviceObservedState::Started);
    let stopped = simulator("OFF", "iPhone C", DeviceObservedState::Stopped);
    let fixture = Fixture::with(Parts {
        devices: vec![silent.clone(), fine, stopped],
        driver: Some(Driver::silencing(&["SILENT"])),
        ..Parts::default()
    });
    let named = DaemonMicrophoneDriverSimulator { device_id: silent.device_id.clone(), name: silent.name.clone() };

    let before = fixture.application.microphone_driver_status().await.unwrap();
    let mut open: Vec<&str> = before.open_simulators.iter().map(|simulator| simulator.name.as_str()).collect();
    open.sort_unstable();
    assert_eq!(open, ["iPhone A", "iPhone B"]);
    assert_eq!(before.simulators_without_sound, [named]);

    let install = DaemonMicrophoneDriverAction::Install;
    fixture.application.change_microphone_driver(install, false, None).await.unwrap();
    assert_eq!(fixture.lifecycle(), []);

    let after = fixture.application.change_microphone_driver(install, true, None).await.unwrap();
    assert_eq!(after.status, DaemonMicrophoneDriverStatus::Installed);
    assert_eq!(fixture.lifecycle(), [silent.device_id.clone(), silent.device_id]);
    fixture.finish().await;
}

#[tokio::test]
async fn a_host_without_the_driver_reports_the_capability_as_unavailable() {
    let fixture = Fixture::new();
    let read = fixture.application.microphone_driver_status().await.unwrap_err();
    assert_eq!(read.code, TrailErrorCode::CapabilityUnavailable);
    let change = fixture
        .application
        .change_microphone_driver(DaemonMicrophoneDriverAction::Install, false, None)
        .await
        .unwrap_err();
    assert_eq!(change.message, "Trail Microphone is not available on this host.");
    fixture.finish().await;
}

#[tokio::test]
async fn a_saved_source_survives_reopening_and_stays_scoped_to_its_app() {
    let fixture = Fixture::new();
    let mut greeting = speech();
    greeting.language = Some("en-US".to_owned());
    let saved = fixture.application.save_microphone_preset("", "Greeting", greeting, true).unwrap();
    let id = saved.presets[0].id.clone();

    let reopened = DaemonApplication::new(DaemonApplicationConfiguration::new(
        fixture.application.runtime().clone(),
        fixture.directory.path().join("data"),
        fixture.directory.path().join("cache"),
    ));
    assert_eq!(reopened.microphone_presets(APP).unwrap(), saved);
    assert!(reopened.microphone_presets("com.example.other").unwrap().presets.is_empty());
    let mut sound = MicrophoneSelection::of("file", Some(APP));
    sound.path = Some(std::path::absolute("/tmp/example.wav").unwrap().to_string_lossy().into_owned());
    sound.r#loop = Some(true);
    let updated = reopened.save_microphone_preset(&id, "Sound", sound.clone(), true).unwrap();
    assert_eq!(updated.presets.len(), 1);
    assert_eq!(updated.presets[0].id, id);
    assert_eq!(updated.presets[0].name, "Sound");
    assert_eq!(updated.presets[0].selection, sound);
    assert!(fixture.application.delete_microphone_preset(APP, &id).unwrap().presets.is_empty());
    fixture.finish().await;
}

#[tokio::test]
async fn what_an_app_hears_joins_its_recent_sources() {
    let provider = Provider::new("notDetermined", &["silence", "speech"]);
    let fixture = Fixture::with(Parts { provider: Some(provider.clone()), ..Parts::default() });
    fixture.application.set_microphone(&fixture.device_id, speech(), &cli()).await.unwrap();
    let mut changes = fixture.application.microphone_preset_changes(APP);
    provider.emit(MicrophoneProviderEvent::Started);
    changes.next().await.unwrap();
    let library = fixture.application.microphone_presets(APP).unwrap();
    assert_eq!(library.presets.len(), 1);
    assert_eq!(library.presets[0].name, "Hello");
    assert!(!library.presets[0].pinned);
    assert!(library.presets[0].used_at.is_some());
    fixture.finish().await;
}

#[tokio::test]
async fn reading_the_simulator_microphone_driver_does_not_wait_for_android_discovery() {
    let android = Arc::new(FakeSessionAdapter::with_fixtures(
        "fake-android",
        DeviceNamespace::AndroidEmulator,
        Vec::new(),
        None,
        None,
        None,
    ));
    let ios = Arc::new(FakeSessionAdapter::new(Vec::new()));
    let runtime =
        DaemonRuntimeService::new(DaemonRuntimeServiceConfiguration::new("boot", vec![android.clone(), ios.clone()]))
            .unwrap();
    let directory = tempfile::tempdir().unwrap();
    let mut configuration =
        DaemonApplicationConfiguration::new(runtime, directory.path().join("data"), directory.path().join("cache"));
    configuration.microphone_driver = Some(Driver::silencing(&[]) as Arc<dyn DaemonMicrophoneDriverControlling>);
    let application = DaemonApplication::new(configuration);

    application.microphone_driver_status().await.unwrap();

    let stages: Vec<FakeSessionStage> = ios.recorded_events().iter().map(|event| event.stage).collect();
    assert_eq!(stages, [FakeSessionStage::Discovery]);
    assert!(android.recorded_events().is_empty());
    application.begin_shutdown().await;
}
