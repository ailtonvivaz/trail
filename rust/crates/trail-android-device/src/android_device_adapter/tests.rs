use std::collections::HashMap;
use std::path::Path;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use trail_android::adb::{
    AdbConnectOutcome, AdbDeviceEntry, AdbDisconnectOutcome, AdbHostAddress, AdbMdnsService, AdbPairOutcome,
    AdbPairingSecret, AdbServerError, parse_device_list,
};
use trail_android::command::{AndroidCommand, CommandResult};
use trail_android_runner::{
    AndroidRunnerArtifact, AndroidRunnerArtifactError, AndroidRunnerArtifactIdentities, AndroidRunnerArtifactInputs,
    AndroidRunnerArtifactManifest, AndroidRunnerArtifactMaterializing, AndroidRunnerInstallOutcome,
    AndroidRunnerInstallReceipt, AndroidRunnerInstallTarget, AndroidRunnerInstallerError, AndroidRunnerInstalling,
    AndroidRunnerLaunchError, AndroidRunnerProcessExecuting, AndroidRunnerProcessResult,
    AndroidRunnerProcessSupervisor, AndroidRunnerRunningProcess, AndroidRunnerSessionCapabilityConnection,
    AndroidRunnerSessionOpenRequest, AndroidRunnerSessionOpening,
};
use trail_base::testing::FakeRuntimeClock;
use trail_base::{ContinuousRuntimeClock, capability_of};
use trail_device::{
    DeviceDisconnection, DeviceLockConnection, DeviceLockState, DeviceTransport, PhysicalDeviceDiagnostic,
};
use uuid::Uuid;

use super::*;
use crate::test_support::*;
use crate::{AdbDeviceTracking, AndroidDeviceIdentity, AndroidDeviceIdentityReading, AndroidPresenceBackoff};

type Update = Result<Vec<AdbDeviceEntry>, AdbServerError>;

const WIFI_SERIAL: &str = "adb-TESTSERIAL01-aBcDeF._adb-tls-connect._tcp";
const NETWORK_SERIAL: &str = "192.0.2.116:43007";
const BOTH: &str = "TESTSERIAL01 device usb:1 transport_id:55\n192.0.2.116:43007 device transport_id:56";

#[derive(Default)]
struct ScriptedTracker {
    streams: Mutex<Vec<tokio::sync::mpsc::Sender<Update>>>,
}

impl ScriptedTracker {
    fn subscriptions(&self) -> usize {
        lock(&self.streams).len()
    }

    async fn subscribed(&self) {
        eventually(|| self.subscriptions() > 0).await;
    }

    fn send(&self, text: &str) {
        let sent = lock(&self.streams).last().expect("a subscription").try_send(Ok(parse_device_list(text)));
        sent.expect("room");
    }
}

impl AdbDeviceTracking for ScriptedTracker {
    fn track_devices(&self) -> tokio::sync::mpsc::Receiver<Update> {
        let (sender, receiver) = tokio::sync::mpsc::channel(16);
        lock(&self.streams).push(sender);
        receiver
    }
}

/// Answers each serial it knows; the first `failures` reads fail.
#[derive(Default)]
struct Identities {
    by_serial: Mutex<HashMap<String, AndroidDeviceIdentity>>,
    calls: AtomicUsize,
    failures: usize,
}

impl Identities {
    fn knowing(pairs: &[(&str, AndroidDeviceIdentity)]) -> Arc<Self> {
        let by_serial = pairs.iter().map(|(serial, identity)| ((*serial).to_owned(), identity.clone())).collect();
        Arc::new(Self { by_serial: Mutex::new(by_serial), ..Self::default() })
    }

    fn set(&self, serial: &str, identity: AndroidDeviceIdentity) {
        lock(&self.by_serial).insert(serial.to_owned(), identity);
    }
}

#[async_trait]
impl AndroidDeviceIdentityReading for Identities {
    async fn read(&self, adb_serial: &str) -> Result<AndroidDeviceIdentity, AdbServerError> {
        let call = self.calls.fetch_add(1, Ordering::SeqCst) + 1;
        let identity = lock(&self.by_serial).get(adb_serial).cloned();
        match identity {
            Some(identity) if call > self.failures => Ok(identity),
            _ => Err(AdbServerError::Failed {
                service: format!("host:transport:{adb_serial}"),
                reason: "device offline".to_owned(),
            }),
        }
    }
}

fn presence_of(tracker: &Arc<ScriptedTracker>, identities: &Arc<Identities>) -> Arc<AndroidPhysicalDevicePresence> {
    Arc::new(AndroidPhysicalDevicePresence::new(
        tracker.clone(),
        identities.clone(),
        AndroidPresenceBackoff::STANDARD,
        AndroidPresenceBackoff::IDENTITY_READ,
        ContinuousRuntimeClock::shared(),
    ))
}

/// The parts of an adapter that would reach a real adb server, replaced.
fn parts(
    setup: Option<AndroidDeviceRunnerSetup>,
    presence: Arc<AndroidPhysicalDevicePresence>,
    shell: Arc<DeviceShell>,
    clock: SharedClock,
) -> AndroidDeviceAdapterParts {
    let mut parts = AndroidDeviceAdapterParts::new(setup, presence, shell, clock);
    parts.server_version_reader = Arc::new(SilentServer);
    parts.device_shell = Arc::new(NoDeviceShell);
    parts.pairing_control = Arc::new(NoPairing);
    parts
}

struct SilentServer;

#[async_trait]
impl AdbServerVersionReading for SilentServer {
    async fn server_version(&self) -> Result<usize, AdbServerError> {
        Err(AdbServerError::ServerUnavailable { port: 5037 })
    }
}

struct NoPairing;

#[async_trait]
impl AdbPairingControlling for NoPairing {
    async fn pair(&self, _: &AdbHostAddress, _: &AdbPairingSecret) -> Result<AdbPairOutcome, AdbServerError> {
        Err(AdbServerError::ServerUnavailable { port: 5037 })
    }

    async fn connect(&self, _: &AdbHostAddress) -> Result<AdbConnectOutcome, AdbServerError> {
        Err(AdbServerError::ServerUnavailable { port: 5037 })
    }

    async fn disconnect_target(&self, _: &str) -> Result<AdbDisconnectOutcome, AdbServerError> {
        Err(AdbServerError::ServerUnavailable { port: 5037 })
    }

    async fn is_mdns_running(&self) -> Result<bool, AdbServerError> {
        Ok(false)
    }

    async fn mdns_services(&self) -> Result<Vec<AdbMdnsService>, AdbServerError> {
        Ok(Vec::new())
    }
}

fn booted(boot_id: &str) -> AndroidDeviceIdentity {
    AndroidDeviceIdentity { boot_id: Some(boot_id.to_owned()), ..moto() }
}

fn old_phone() -> AndroidDeviceIdentity {
    AndroidDeviceIdentity {
        serial_number: "OLD1".to_owned(),
        manufacturer: "x".to_owned(),
        model: "Old".to_owned(),
        release_version: "7.1".to_owned(),
        sdk_level: Some(25),
        ..AndroidDeviceIdentity::default()
    }
}

fn route(observation: &AndroidPhysicalDeviceObservation, transport: DeviceTransport) -> AndroidPhysicalRoute {
    observation.routes.iter().find(|route| route.transport == transport).expect("a route").clone()
}

// Power state

fn both(identity: AndroidDeviceIdentity) -> AndroidPhysicalDeviceObservation {
    observe(BOTH, &[(SERIAL, identity.clone()), (NETWORK_SERIAL, identity)])
}

fn power(
    observation: Option<&AndroidPhysicalDeviceObservation>,
    live_route: Option<&AndroidPhysicalRoute>,
) -> DeviceObservedState {
    AndroidDeviceAdapter::power_state(observation, live_route)
}

#[test]
fn without_a_live_generation_any_usable_route_is_started_and_gone_is_unavailable() {
    assert_eq!(power(Some(&both(moto())), None), DeviceObservedState::Started);
    assert_eq!(power(None, None), DeviceObservedState::Unavailable);
    let untrusted = observe("TESTSERIAL01 unauthorized usb:1 transport_id:44", &[]);
    assert_eq!(power(Some(&untrusted), None), DeviceObservedState::Unavailable);
    let unsupported = observe("OLD1 device usb:1 transport_id:9", &[("OLD1", old_phone())]);
    assert_eq!(power(Some(&unsupported), None), DeviceObservedState::Unavailable);
}

#[test]
fn a_wifi_generation_yields_to_a_same_boot_usable_usb_route_only() {
    let observation = both(booted("boot-1"));
    let wifi = route(&observation, DeviceTransport::Network);
    let usb = route(&observation, DeviceTransport::Usb);
    let boot = observation.identity.as_ref().and_then(|identity| identity.boot_id.clone()).expect("a boot");
    let preferred =
        |observation: Option<&AndroidPhysicalDeviceObservation>, live: Option<&AndroidPhysicalRoute>, boot: &str| {
            AndroidDeviceAdapter::preferred_route_available(observation, live, boot)
        };

    assert!(preferred(Some(&observation), Some(&wifi), &boot));
    // A generation already on USB never moves to Wi‑Fi.
    assert!(!preferred(Some(&observation), Some(&usb), &boot));
    // Another boot, or no live route, or no USB route, or USB not usable.
    assert!(!preferred(Some(&observation), Some(&wifi), "other"));
    assert!(!preferred(Some(&observation), None, &boot));
    assert!(!preferred(None, Some(&wifi), &boot));
    let identities = [(SERIAL, booted("boot-1")), (NETWORK_SERIAL, booted("boot-1"))];
    let wifi_only = observe("192.0.2.116:43007 device transport_id:56", &identities);
    assert!(!preferred(Some(&wifi_only), Some(&wifi), &boot));
    let usb_unauthorized = observe(
        "TESTSERIAL01 unauthorized usb:1 transport_id:55\n192.0.2.116:43007 device transport_id:56",
        &identities,
    );
    assert!(!preferred(Some(&usb_unauthorized), Some(&wifi), &boot));
    // USB present but its identity (boot) not read yet.
    assert!(!preferred(Some(&both(moto())), Some(&wifi), &boot));
}

#[test]
fn a_generation_on_wifi_ends_when_its_transport_goes_even_with_the_cable_plugged_in() {
    let observation = both(moto());
    let wifi = route(&observation, DeviceTransport::Network);
    assert_eq!(power(Some(&observation), Some(&wifi)), DeviceObservedState::Started);

    let usb_only = observe("TESTSERIAL01 device usb:1 transport_id:55", &[(SERIAL, moto())]);
    assert_eq!(power(Some(&usb_only), Some(&wifi)), DeviceObservedState::Unavailable);
}

#[test]
fn a_replug_is_a_new_transport_id_and_the_old_generation_is_over() {
    let before = observe("TESTSERIAL01 device usb:1 transport_id:44", &[(SERIAL, moto())]);
    let live = before.active_route().expect("a route").clone();
    let after = observe("TESTSERIAL01 device usb:1 transport_id:54", &[(SERIAL, moto())]);
    assert_eq!(power(Some(&after), Some(&live)), DeviceObservedState::Unavailable);
    // A replug or a missing device reads as disconnected (no other diagnostic).
    assert_eq!(AndroidDeviceAdapter::unavailability(Some(&after), Some(&live)), None);
    assert_eq!(AndroidDeviceAdapter::unavailability(None, Some(&live)), None);
}

#[test]
fn a_generation_whose_transport_loses_its_authorization_is_untrusted_not_disconnected() {
    let before = observe("TESTSERIAL01 device usb:1 transport_id:44", &[(SERIAL, moto())]);
    let live = before.active_route().expect("a route").clone();
    let revoked = observe("TESTSERIAL01 unauthorized usb:1 transport_id:44", &[(SERIAL, moto())]);
    assert_eq!(power(Some(&revoked), Some(&live)), DeviceObservedState::Unavailable);
    let diagnostic = AndroidDeviceAdapter::unavailability(Some(&revoked), Some(&live)).expect("a diagnostic");
    assert_eq!(diagnostic.code, PhysicalDeviceDiagnostic::DeviceUntrusted.as_str());
    let error = TrailError::physical_device_unavailable(&before.device_id, Some(&diagnostic));
    assert!(!error.is_device_disconnection());
    assert!(error.details.iter().any(|detail| detail.key == "reason" && detail.value == "device_untrusted"));
}

// The adapter over a presence

struct Discovering {
    tracker: Arc<ScriptedTracker>,
    presence: Arc<AndroidPhysicalDevicePresence>,
    adapter: Arc<AndroidDeviceAdapter>,
}

fn without_runner() -> Discovering {
    let tracker = Arc::new(ScriptedTracker::default());
    let presence = presence_of(&tracker, &Identities::knowing(&[(SERIAL, moto())]));
    let adapter =
        AndroidDeviceAdapter::new(parts(None, presence.clone(), DeviceShell::new(), ContinuousRuntimeClock::shared()));
    Discovering { tracker, presence, adapter }
}

async fn discover(adapter: &Arc<AndroidDeviceAdapter>, tracker: &ScriptedTracker, text: &str) -> Vec<DeviceDescriptor> {
    let (devices, ()) = tokio::join!(adapter.discover_devices(), async {
        tracker.subscribed().await;
        tracker.send(text);
    });
    devices.expect("discovered")
}

#[tokio::test]
async fn discovery_waits_for_adbs_first_answer_and_the_identity_read_then_lists_the_phone() {
    let rig = without_runner();
    let devices =
        discover(&rig.adapter, &rig.tracker, "TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:44").await;

    assert_eq!(
        devices.iter().map(|device| device.device_id.as_str()).collect::<Vec<_>>(),
        ["android-device:TESTSERIAL01"]
    );
    assert_eq!(devices[0].runtime, "Android 15");
    assert_eq!(rig.adapter.live_power_state(&device_id()).await, Some(DeviceObservedState::Started));
    let emulator = DeviceId::new(DeviceNamespace::AndroidEmulator, "Pixel").expect("a device id");
    assert_eq!(rig.adapter.live_power_state(&emulator).await, None);
    rig.adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn a_live_generations_route_decides_the_power_state() {
    let rig = without_runner();
    discover(&rig.adapter, &rig.tracker, "TESTSERIAL01 device usb:1 transport_id:44").await;

    let live = rig.presence.current().devices[0].active_route().expect("a route").clone();
    rig.adapter.bind_generation(&device_id(), live);
    assert_eq!(rig.adapter.live_power_state(&device_id()).await, Some(DeviceObservedState::Started));

    let mut changes = rig.adapter.catalog_changes();
    changes.next().await;
    rig.tracker.send("TESTSERIAL01 device usb:1 transport_id:54");
    while rig.presence.current().devices[0].routes[0].transport_id.as_deref() != Some("54") {
        changes.next().await;
    }
    assert_eq!(rig.adapter.live_power_state(&device_id()).await, Some(DeviceObservedState::Unavailable));
    rig.adapter.unbind_generation(&device_id());
    assert_eq!(rig.adapter.live_power_state(&device_id()).await, Some(DeviceObservedState::Started));
    rig.adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn discovery_with_no_adb_answer_returns_empty_once_the_settle_bound_passes() {
    let presence = presence_of(&Arc::default(), &Identities::knowing(&[]));
    presence.start();
    let snapshot = presence.settled(Duration::from_millis(20)).await;
    assert!(snapshot.devices.is_empty());
    assert!(!snapshot.observed);
    presence.stop();
}

#[tokio::test]
async fn a_failed_identity_read_settles_discovery_and_is_retried_while_the_transport_stays_usable() {
    let tracker = Arc::new(ScriptedTracker::default());
    let by_serial = Mutex::new(HashMap::from([(SERIAL.to_owned(), moto())]));
    let reader = Arc::new(Identities { by_serial, failures: 1, ..Identities::default() });
    let presence = presence_of(&tracker, &reader);
    presence.start();
    let mut updates = presence.updates();
    tracker.subscribed().await;
    tracker.send("TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:44");

    let settled = presence.settled(Duration::from_secs(2)).await;
    assert!(settled.is_settled());
    assert_eq!(settled.devices[0].identity, None);
    let identified = |snapshot: &crate::AndroidPhysicalPresenceSnapshot| {
        snapshot.devices.first().is_some_and(|device| device.identity.is_some())
    };
    while !identified(&presence.current()) {
        updates.next().await.expect("the presence runs");
    }
    assert_eq!(reader.calls.load(Ordering::SeqCst), 2);
    presence.stop();
}

#[tokio::test]
async fn a_stopped_presence_never_tracks_again() {
    let tracker = Arc::new(ScriptedTracker::default());
    let presence = presence_of(&tracker, &Identities::knowing(&[]));
    presence.stop();
    presence.start();
    tokio::time::sleep(Duration::from_millis(20)).await;
    assert_eq!(tracker.subscriptions(), 0);
}

fn token(device: &DeviceDescriptor, boot_identity: &str, ordinal: u64, session_id: &str) -> GenerationToken {
    GenerationToken {
        daemon_boot_id: "daemon".to_owned(),
        device_id: device.device_id.clone(),
        boot_identity: boot_identity.to_owned(),
        ordinal,
        session_id: session_id.to_owned(),
    }
}

#[tokio::test]
async fn without_a_runner_setup_a_session_is_refused_leaving_nothing_behind() {
    let rig = without_runner();
    let observation = observe("TESTSERIAL01 device usb:1 transport_id:44", &[(SERIAL, moto())]);
    let device = AndroidDeviceDescriptorMapper::descriptor(&observation, None, 1).expect("a descriptor");

    let failure = rig
        .adapter
        .create_session(&device, &token(&device, "b", 1, "s"), &RuntimePolicy::default())
        .await
        .err()
        .expect("createSession should fail");
    assert_eq!(failure.error.code, TrailErrorCode::CapabilityUnavailable);
    assert!(failure.resource_absence_proven);
    assert!(rig.adapter.stop_device(&device.device_id).await.is_err());
}

// Session setup

struct StubMaterializer;

#[async_trait]
impl AndroidRunnerArtifactMaterializing for StubMaterializer {
    async fn materialize(
        &self,
        inputs: AndroidRunnerArtifactInputs,
    ) -> Result<AndroidRunnerArtifact, AndroidRunnerArtifactError> {
        let identities = AndroidRunnerArtifactIdentities::approved();
        let manifest = AndroidRunnerArtifactManifest {
            format_version: AndroidRunnerArtifactManifest::CURRENT_FORMAT_VERSION,
            artifact_generation: "artifact-1".to_owned(),
            build_identity: "build-1".to_owned(),
            application_id: identities.application_id,
            instrumentation_runner: identities.instrumentation_runner,
            metadata_provider_authority: identities.metadata_provider_authority,
            protocol_major: identities.protocol_major,
            protocol_minor: identities.protocol_minor,
            version_code: 1,
            version_name: "1.0".to_owned(),
            apk: "runner.apk".to_owned(),
            apk_sha256: "a".repeat(64),
        };
        Ok(AndroidRunnerArtifact::new(inputs.cache_directory, manifest, "cache-1", Vec::new()))
    }
}

#[derive(Default)]
struct StubInstaller {
    installed: Mutex<Vec<String>>,
    invalidated: Mutex<Vec<String>>,
}

#[async_trait]
impl AndroidRunnerInstalling for StubInstaller {
    async fn ensure_installed(
        &self,
        artifact: &AndroidRunnerArtifact,
        target: &AndroidRunnerInstallTarget,
        _adb_executable: &Path,
        _timeout: Duration,
        _force_reinstall: bool,
    ) -> Result<AndroidRunnerInstallReceipt, AndroidRunnerInstallerError> {
        lock(&self.installed).push(target.serial.clone());
        Ok(AndroidRunnerInstallReceipt {
            target: target.clone(),
            artifact_generation: artifact.manifest.artifact_generation.clone(),
            version_code: artifact.manifest.version_code,
            outcome: AndroidRunnerInstallOutcome::Installed,
        })
    }

    async fn invalidate(&self, serial: &str) {
        lock(&self.invalidated).push(serial.to_owned());
    }
}

#[derive(Default)]
struct StubOpener {
    serials: Mutex<Vec<String>>,
    devices: Mutex<Vec<DeviceId>>,
}

#[async_trait]
impl AndroidRunnerSessionOpening for StubOpener {
    async fn open(
        &self,
        request: AndroidRunnerSessionOpenRequest<'_>,
    ) -> Result<Arc<dyn AndroidRunnerSessionCapabilityConnection>, AndroidRunnerLaunchError> {
        lock(&self.serials).push(request.serial.to_owned());
        lock(&self.devices).push(request.expectation.generation_token.device_id.clone());
        Ok(FakeRunner::new())
    }
}

/// An `am instrument` that runs until terminated.
struct StubRunnerProcess {
    identity: Uuid,
    ended: tokio::sync::watch::Sender<bool>,
}

fn clean_exit() -> CommandResult {
    exited(0, "", "")
}

#[async_trait]
impl AndroidRunnerRunningProcess for StubRunnerProcess {
    fn identity(&self) -> Uuid {
        self.identity
    }

    async fn wait(&self) -> AndroidRunnerProcessResult {
        let mut ended = self.ended.subscribe();
        // The sender lives as long as `self`.
        let _ = ended.wait_for(|ended| *ended).await;
        Ok(clean_exit())
    }

    async fn wait_until_terminal(&self) {
        let _ = self.wait().await;
    }

    async fn terminate(&self) -> Option<CommandResult> {
        self.ended.send_replace(true);
        Some(clean_exit())
    }
}

struct StubProcessExecutor;

impl AndroidRunnerProcessExecuting for StubProcessExecutor {
    fn start(&self, _command: AndroidCommand) -> Arc<dyn AndroidRunnerRunningProcess> {
        Arc::new(StubRunnerProcess { identity: Uuid::new_v4(), ended: tokio::sync::watch::Sender::new(false) })
    }
}

struct Rig {
    tracker: Arc<ScriptedTracker>,
    shell: Arc<DeviceShell>,
    opener: Arc<StubOpener>,
    installer: Arc<StubInstaller>,
    identities: Arc<Identities>,
    presence: Arc<AndroidPhysicalDevicePresence>,
    adapter: Arc<AndroidDeviceAdapter>,
}

impl Rig {
    fn new() -> Self {
        Self::with(ContinuousRuntimeClock::shared(), Duration::from_secs(5))
    }

    fn with(clock: SharedClock, reboot_timeout: Duration) -> Self {
        let tracker = Arc::new(ScriptedTracker::default());
        let identities = Identities::knowing(&[(SERIAL, booted("boot-1"))]);
        let presence = presence_of(&tracker, &identities);
        let shell = DeviceShell::new();
        let opener = Arc::new(StubOpener::default());
        let installer = Arc::new(StubInstaller::default());
        let inputs = AndroidRunnerArtifactInputs::new(
            "/tmp/trail-tests-runner-cache",
            Vec::new(),
            AndroidRunnerArtifactIdentities::approved(),
        );
        let mut setup = AndroidDeviceRunnerSetup::new("adb", inputs, 38_173);
        setup.unlock_poll_interval = Duration::from_millis(5);
        setup.reboot_timeout = reboot_timeout;
        setup.boot_completed_poll_interval = Duration::from_millis(5);
        let mut parts = parts(Some(setup), presence.clone(), shell.clone(), clock.clone());
        parts.artifact_materializer = Arc::new(StubMaterializer);
        parts.installer = installer.clone();
        parts.process_supervisor =
            Arc::new(AndroidRunnerProcessSupervisor::new(Arc::new(StubProcessExecutor), shell.clone(), clock));
        parts.session_opener = opener.clone();
        let adapter = AndroidDeviceAdapter::new(parts);
        Self { tracker, shell, opener, installer, identities, presence, adapter }
    }

    /// Plugs the phone in and returns its descriptor once identified.
    async fn plug_in(&self) -> DeviceDescriptor {
        let text = "TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:44";
        discover(&self.adapter, &self.tracker, text).await.remove(0)
    }

    async fn open(
        &self,
        device: &DeviceDescriptor,
        ordinal: u64,
        session_id: &str,
    ) -> Arc<dyn DeviceSessionConnection> {
        let token = token(device, "boot-1", ordinal, session_id);
        match self.adapter.create_session(device, &token, &RuntimePolicy::default()).await {
            Ok(connection) => connection,
            Err(failure) => panic!("createSession failed: {}", failure.error),
        }
    }

    async fn power(&self) -> Option<DeviceObservedState> {
        self.adapter.live_power_state(&device_id()).await
    }
}

async fn lock_state(connection: &Arc<dyn DeviceSessionConnection>) -> DeviceLockState {
    let lockable = capability_of::<dyn DeviceLockConnection, _>(connection).expect("a lockable connection");
    lockable.device_lock_state().await
}

/// Yields until the awaited condition holds; a condition that never does fails the test.
macro_rules! until {
    ($condition:expr) => {
        tokio::time::timeout(Duration::from_secs(10), async {
            while !$condition {
                tokio::task::yield_now().await;
            }
        })
        .await
        .expect("the condition never held")
    };
}

#[tokio::test]
async fn an_unlocked_phone_gets_a_runner_on_its_route_and_the_generation_follows_that_route() {
    let rig = Rig::new();
    let device = rig.plug_in().await;
    assert_eq!(device.boot_identity.as_deref(), Some("boot-1"));

    let connection = rig.open(&device, 1, "s1").await;
    assert_eq!(*lock(&rig.opener.serials), [SERIAL]);
    assert_eq!(*lock(&rig.opener.devices), std::slice::from_ref(&device.device_id));
    assert_eq!(*lock(&rig.installer.installed), [SERIAL]);
    assert_eq!(lock_state(&connection).await, DeviceLockState::Unlocked);
    assert_eq!(rig.power().await, Some(DeviceObservedState::Started));
    // Unlike the emulator, no curated `adb reverse` set: each rule opens a Mac port to every app.
    assert!(rig.shell.command_log().iter().all(|command| !command.iter().any(|word| word == "reverse")));

    // A replug is another transport: the live generation is over for the power watch.
    rig.tracker.send("TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:54");
    until!(rig.power().await == Some(DeviceObservedState::Unavailable));

    // Its teardown releases the route; the device is usable again for the next generation.
    connection.shutdown().await;
    assert_eq!(rig.power().await, Some(DeviceObservedState::Started));
    rig.adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn a_session_opened_over_wifi_sees_the_cable_of_the_same_boot_as_the_preferred_route() {
    let rig = Rig::new();
    rig.identities.set(WIFI_SERIAL, booted("boot-1"));
    let wifi_line = format!("{WIFI_SERIAL} device model:moto_g54_5G transport_id:47");
    let device = discover(&rig.adapter, &rig.tracker, &wifi_line).await.remove(0);
    let connection = rig.open(&device, 1, "s1").await;
    assert_eq!(*lock(&rig.opener.serials), [WIFI_SERIAL]);
    assert!(!rig.adapter.live_preferred_route_available(&device.device_id).await);

    rig.tracker.send(&format!("{wifi_line}\nTESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:54"));
    until!(rig.adapter.live_preferred_route_available(&device.device_id).await);
    assert_eq!(rig.power().await, Some(DeviceObservedState::Started));

    // After the teardown there is no live generation: nothing to move.
    connection.shutdown().await;
    assert!(!rig.adapter.live_preferred_route_available(&device.device_id).await);
    rig.adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn right_after_a_boot_the_session_comes_up_locked_and_starts_the_runner_at_the_first_unlock() {
    let rig = Rig::new();
    rig.shell.set_user_storage("false");
    let device = rig.plug_in().await;

    let connection = rig.open(&device, 1, "s1").await;
    assert_eq!(lock_state(&connection).await, DeviceLockState::Locked);
    assert!(lock(&rig.opener.serials).is_empty());

    rig.shell.set_user_storage("true");
    until!(lock_state(&connection).await == DeviceLockState::Unlocked);
    assert_eq!(*lock(&rig.opener.serials), [SERIAL]);
    connection.shutdown().await;
    rig.adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn a_failed_operation_waits_for_adbs_push_before_calling_the_route_lost_and_only_that_long() {
    let rig = Rig::new();
    let device = rig.plug_in().await;
    let live = rig.presence.current().devices[0].active_route().expect("a route").clone();

    // Nothing changes: the route is there, the answer comes after the settle bound.
    assert!(!rig.adapter.generation_route_lost(&device.device_id, &live).await);

    // The cable comes out a moment after the Runner noticed.
    let (lost, ()) = tokio::join!(rig.adapter.generation_route_lost(&device.device_id, &live), async {
        tokio::time::sleep(Duration::from_millis(50)).await;
        rig.tracker.send("");
    });
    assert!(lost);
    rig.adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn a_quarantined_generation_whose_cable_was_pulled_is_proven_absent_over_the_same_boots_wifi_route() {
    let rig = Rig::new();
    rig.identities.set(WIFI_SERIAL, booted("boot-1"));
    let device = rig.plug_in().await;
    let connection = rig.open(&device, 1, "s1").await;

    // The cable comes out; the same boot stays reachable over Wi-Fi.
    rig.shell.set_gone(&[SERIAL]);
    // Retiring runs the teardown first, as the runtime does: it cannot prove absence over the
    // vanished serial, and it unbinds the generation's live route before quarantine recovery.
    let teardown = connection.shutdown().await;
    assert!(!teardown.resource_absence_proven);
    rig.tracker.send(&format!("{WIFI_SERIAL} device model:moto_g54_5G transport_id:47"));
    // The route shows before the phone's boot identity is read over it.
    until!(rig.presence.current().devices.first().is_some_and(|observed| {
        observed.identity.as_ref().and_then(|identity| identity.boot_id.as_deref()) == Some("boot-1")
            && observed.active_route().is_some_and(|route| route.adb_serial == WIFI_SERIAL)
    }));
    let before = rig.shell.command_log().len();

    let report = rig.adapter.recover_session_absence(&device.device_id).await;

    assert!(report.resource_absence_proven);
    let recovery = rig.shell.command_log().split_off(before);
    let guest: Vec<&Vec<String>> =
        recovery.iter().filter(|command| command.first().is_some_and(|word| word == "-s")).collect();
    assert!(guest.iter().any(|command| command.iter().any(|word| word == "force-stop")));
    assert!(guest.iter().all(|command| command[1] == WIFI_SERIAL));
    assert_eq!(rig.power().await, Some(DeviceObservedState::Started));
    rig.adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn a_token_for_another_boot_is_refused_before_anything_starts() {
    let rig = Rig::new();
    let device = rig.plug_in().await;
    let failure = rig
        .adapter
        .create_session(&device, &token(&device, "boot-0", 1, "s1"), &RuntimePolicy::default())
        .await
        .err()
        .expect("createSession should fail");
    assert_eq!(failure.error.code, TrailErrorCode::DeviceNotReady);
    assert!(failure.resource_absence_proven);
    assert!(lock(&rig.opener.serials).is_empty());
    assert_eq!(rig.power().await, Some(DeviceObservedState::Started));
    rig.adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn one_generation_per_device_a_second_session_waits_for_the_first_to_end() {
    let rig = Rig::new();
    let device = rig.plug_in().await;
    let first = rig.open(&device, 1, "s1").await;
    let second =
        rig.adapter.create_session(&device, &token(&device, "boot-1", 2, "s2"), &RuntimePolicy::default()).await;
    assert!(second.is_err());
    first.shutdown().await;
    rig.adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn restart_sends_adb_reboot_and_waits_for_a_new_boot_id_and_boot_completed() {
    let rig = Rig::new();
    let device = rig.plug_in().await;
    assert_eq!(device.boot_identity.as_deref(), Some("boot-1"));

    let id = device.device_id.clone();
    let (result, ()) = tokio::join!(rig.adapter.restart_device(&id), async {
        until!(!rig.shell.reboot_serials().is_empty());
        assert_eq!(rig.shell.reboot_serials(), [SERIAL]);

        // The device drops off adb, then returns on a new transport with boot-2.
        rig.shell.set_boot_completed("0");
        rig.tracker.send("");
        rig.identities.set(SERIAL, booted("boot-2"));
        rig.tracker.send("TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:55");
        rig.shell.set_boot_completed("1");
    });

    let result = result.expect("restarted");
    assert!(!result.was_stopped);
    assert_eq!(result.device.boot_identity.as_deref(), Some("boot-2"));
    assert_eq!(result.device.observed_state, DeviceObservedState::Started);
    rig.adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn a_reboot_that_takes_the_connection_down_before_adb_answers_still_waits_for_the_new_boot() {
    let rig = Rig::new();
    let device = rig.plug_in().await;
    rig.shell.leave_reboot_unanswered();

    let id = device.device_id.clone();
    let (result, ()) = tokio::join!(rig.adapter.restart_device(&id), async {
        until!(!rig.shell.reboot_serials().is_empty());
        rig.tracker.send("");
        rig.identities.set(SERIAL, booted("boot-2"));
        rig.tracker.send("TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:55");
    });

    assert_eq!(result.expect("restarted").device.boot_identity.as_deref(), Some("boot-2"));
    rig.adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn a_device_that_returned_from_outside_forgets_its_runner_install_record_once() {
    let rig = Rig::new();
    let device = rig.plug_in().await;

    rig.adapter.device_returned(&device.device_id).await;
    rig.open(&device, 1, "s1").await.shutdown().await;
    assert_eq!(*lock(&rig.installer.invalidated), [SERIAL]);

    rig.open(&device, 2, "s2").await.shutdown().await;
    assert_eq!(*lock(&rig.installer.invalidated), [SERIAL]);
    rig.adapter.shutdown_adapter().await;
}

#[tokio::test]
async fn restart_times_out_cleanly_when_the_device_never_returns_with_a_new_boot_id() {
    let clock = Arc::new(FakeRuntimeClock::new(1_000));
    let rig = Rig::with(clock.clone(), Duration::from_millis(500));
    let device = rig.plug_in().await;

    let id = device.device_id.clone();
    let (result, ()) = tokio::join!(rig.adapter.restart_device(&id), async {
        until!(!rig.shell.reboot_serials().is_empty());
        clock.advance_to_sleep_until(1_000 + 500_000_000).await;
    });

    let error = result.expect_err("restartDevice should time out");
    assert_eq!(error.code, TrailErrorCode::Timeout);
    assert!(error.retryable);
    rig.adapter.shutdown_adapter().await;
}
