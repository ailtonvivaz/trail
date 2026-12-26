//! Fakes of the camera and biometrics tests: the Emulator's control endpoint, a settable locator,
//! a video composer, the host inventory and sandboxed providers.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use tokio::sync::{Notify, oneshot};
use trail_android_control::{
    AndroidEmulatorAudioPacket, AndroidEmulatorControlling, AndroidEmulatorHostCamera, AndroidEmulatorLogcatEntry,
    AndroidEmulatorSensor, AndroidEmulatorStatus,
};
use trail_android_emulator::{
    AndroidEmulatorCameraScene, AndroidEmulatorConfiguration, AndroidEmulatorEnvironmentFile,
};
use trail_base::{Buffering, ThrowingEventStream, TrailError, TrailErrorCode, TrailResult, throwing_event_stream};
use trail_tools::{
    CameraSource, CameraSourceFit, CameraSourceKind, CameraSourceSelection, HostCameraAuthorizationState,
    HostCameraInventory, HostCameraInventoryEntry, HostCameraKind, ToolSessionContext,
};

use super::support::{FakeAdb, Session, host_tools};
use crate::{
    AndroidCameraBackground, AndroidCameraCanvas, AndroidCameraEmulatorLocating, AndroidCameraEmulatorTarget,
    AndroidCameraPng, AndroidCameraRegistry, AndroidCameraStorage, AndroidCameraVideoPreparing,
    AndroidEmulatorPlatform, AndroidEmulatorToolsProvider, no_device_changes,
};

/// The canvas camera tests compose on (safe area 36x48): the same 3:4 safe-area shape as the
/// Emulator's 640x480 with 1/100 of the pixels.
pub(super) const CANVAS: AndroidCameraCanvas =
    AndroidCameraCanvas { width: 64, height: 48, background: AndroidCameraBackground::White };
pub(super) const BUILT_IN_ID: &str = "1FD4B3A2-236E-492B-8CE5-255DD288CE50";
pub(super) const DESK_ID: &str = "7626645E-4425-469E-9D8B-97E0FA59AC75";
pub(super) const APPLICATION: &str = "com.example.camera";

pub(super) fn sandbox() -> tempfile::TempDir {
    tempfile::Builder::new().prefix("trail-android-camera-").tempdir().unwrap()
}

pub(super) fn default_host_cameras() -> Vec<AndroidEmulatorHostCamera> {
    vec![host_camera(BUILT_IN_ID, "FaceTime HD"), host_camera(DESK_ID, "Desk Camera")]
}

pub(super) fn host_camera(id: &str, name: &str) -> AndroidEmulatorHostCamera {
    AndroidEmulatorHostCamera { id: id.to_owned(), name: name.to_owned() }
}

pub(super) fn solid(width: i64, height: i64, background: AndroidCameraBackground) -> Vec<u8> {
    AndroidCameraPng::solid(AndroidCameraCanvas { width, height, background }).unwrap()
}

pub(super) fn webcam(id: Option<&str>, fit: CameraSourceFit) -> CameraSource {
    CameraSource::new(CameraSourceKind::Webcam, None, id.map(str::to_owned), fit, Some(false)).unwrap()
}

pub(super) fn file_source(kind: CameraSourceKind, path: &Path, fit: CameraSourceFit) -> CameraSource {
    CameraSource::new(kind, Some(path.to_string_lossy().into_owned()), None, fit, None).unwrap()
}

pub(super) fn selection(source: CameraSource) -> CameraSourceSelection {
    CameraSourceSelection::new(source, APPLICATION).unwrap()
}

pub(super) fn webcam_scene(id: &str) -> AndroidEmulatorCameraScene {
    AndroidEmulatorCameraScene::Webcam { id: id.to_owned() }
}

/// Writes a marker file per compose and records the fit.
#[derive(Default)]
pub(super) struct FakeVideoPreparer {
    pub composed: Mutex<Vec<CameraSourceFit>>,
    pub posters: Mutex<Vec<PathBuf>>,
}

#[async_trait]
impl AndroidCameraVideoPreparing for FakeVideoPreparer {
    async fn compose(
        &self,
        _source: &Path,
        destination: &Path,
        _canvas: AndroidCameraCanvas,
        fit: CameraSourceFit,
    ) -> TrailResult<()> {
        self.composed.lock().unwrap().push(fit);
        std::fs::write(destination, format!("composed {}", fit.as_str())).unwrap();
        Ok(())
    }

    async fn poster_png(&self, video: &Path, canvas: AndroidCameraCanvas) -> TrailResult<Vec<u8>> {
        self.posters.lock().unwrap().push(video.to_path_buf());
        AndroidCameraPng::solid(canvas)
    }
}

#[derive(Default)]
struct ControlState {
    environment: BTreeMap<String, String>,
    cameras: Vec<AndroidEmulatorHostCamera>,
    fail_set: bool,
    fail_host_cameras: bool,
    reported: Option<AndroidEmulatorCameraScene>,
    set_calls: Vec<BTreeMap<String, String>>,
    host_camera_calls: usize,
    fingerprint_calls: Vec<(i64, bool)>,
}

/// A running Emulator's control endpoint: holds the environment and records every change.
pub(super) struct CameraControl {
    state: Mutex<ControlState>,
}

pub(super) fn control_failure() -> TrailError {
    TrailError::new(TrailErrorCode::Internal, "The fake Emulator failed.")
}

impl CameraControl {
    pub(super) fn new(scene: AndroidEmulatorCameraScene, cameras: Vec<AndroidEmulatorHostCamera>) -> Arc<Self> {
        let state = ControlState { environment: scene.environment(), cameras, ..ControlState::default() };
        Arc::new(Self { state: Mutex::new(state) })
    }

    /// The scene changes outside Trail (Android Studio, the extended controls).
    pub(super) fn show_outside_trail(&self, scene: &AndroidEmulatorCameraScene) {
        self.state.lock().unwrap().environment = scene.environment();
    }

    pub(super) fn fail_sets(&self) {
        self.state.lock().unwrap().fail_set = true;
    }

    pub(super) fn fail_host_camera_calls(&self) {
        self.state.lock().unwrap().fail_host_cameras = true;
    }

    /// Every later set ends with the Emulator showing `scene` instead.
    pub(super) fn report_instead(&self, scene: AndroidEmulatorCameraScene) {
        self.state.lock().unwrap().reported = Some(scene);
    }

    pub(super) fn set_calls(&self) -> Vec<BTreeMap<String, String>> {
        self.state.lock().unwrap().set_calls.clone()
    }

    pub(super) fn scene_modes(&self) -> Vec<String> {
        self.set_calls().iter().filter_map(|call| call.get("scene.mode").cloned()).collect()
    }

    pub(super) fn host_camera_calls(&self) -> usize {
        self.state.lock().unwrap().host_camera_calls
    }

    pub(super) fn fingerprint_calls(&self) -> Vec<(i64, bool)> {
        self.state.lock().unwrap().fingerprint_calls.clone()
    }

    pub(super) fn shown_scene(&self) -> AndroidEmulatorCameraScene {
        AndroidEmulatorCameraScene::from_environment(&self.state.lock().unwrap().environment)
    }
}

#[async_trait]
impl AndroidEmulatorControlling for CameraControl {
    async fn environment(&self) -> TrailResult<BTreeMap<String, String>> {
        Ok(self.state.lock().unwrap().environment.clone())
    }

    async fn set_environment(&self, environment: BTreeMap<String, String>) -> TrailResult<()> {
        let mut state = self.state.lock().unwrap();
        state.set_calls.push(environment.clone());
        if state.fail_set {
            return Err(control_failure());
        }
        // A mismatching Emulator keeps showing its own scene whatever Trail asked for.
        state.environment = state.reported.as_ref().map_or(environment, |scene| scene.environment());
        Ok(())
    }

    async fn host_cameras(&self) -> TrailResult<Vec<AndroidEmulatorHostCamera>> {
        let mut state = self.state.lock().unwrap();
        state.host_camera_calls += 1;
        if state.fail_host_cameras {
            return Err(control_failure());
        }
        Ok(state.cameras.clone())
    }

    async fn gps_fix(&self) -> TrailResult<(f64, f64)> {
        Ok((37.422, -122.084))
    }

    async fn set_gps_fix(&self, _latitude: f64, _longitude: f64) -> TrailResult<()> {
        Ok(())
    }

    async fn send_fingerprint(&self, finger_id: i64, touching: bool) -> TrailResult<()> {
        self.state.lock().unwrap().fingerprint_calls.push((finger_id, touching));
        Ok(())
    }

    async fn set_sensor(&self, _sensor: AndroidEmulatorSensor, _values: Vec<f32>) -> TrailResult<()> {
        Ok(())
    }

    async fn sensor_values(&self, _sensor: AndroidEmulatorSensor) -> TrailResult<Vec<f32>> {
        Ok(vec![0.0; 3])
    }

    async fn status(&self) -> TrailResult<AndroidEmulatorStatus> {
        Err(control_failure())
    }

    fn logcat(&self) -> ThrowingEventStream<AndroidEmulatorLogcatEntry, TrailError> {
        throwing_event_stream(Buffering::Unbounded).1
    }

    fn audio_packets(&self) -> ThrowingEventStream<AndroidEmulatorAudioPacket, TrailError> {
        throwing_event_stream(Buffering::Unbounded).1
    }
}

type BlockedInvocation = Option<oneshot::Sender<BTreeMap<String, String>>>;

/// A control whose `environment()` blocks until the test resumes that invocation.
#[derive(Default)]
pub(super) struct BarrierControl {
    blocked: Mutex<Vec<BlockedInvocation>>,
    started: Notify,
}

impl BarrierControl {
    pub(super) async fn wait_for_invocations(&self, expected: usize) {
        while self.blocked.lock().unwrap().len() < expected {
            self.started.notified().await;
        }
    }

    pub(super) fn resume(&self, invocation: usize, scene: &AndroidEmulatorCameraScene) {
        let sender = self.blocked.lock().unwrap()[invocation].take().unwrap();
        sender.send(scene.environment()).unwrap();
    }
}

#[async_trait]
impl AndroidEmulatorControlling for BarrierControl {
    async fn environment(&self) -> TrailResult<BTreeMap<String, String>> {
        let (sender, receiver) = oneshot::channel();
        self.blocked.lock().unwrap().push(Some(sender));
        self.started.notify_one();
        receiver.await.map_err(|_| control_failure())
    }

    async fn set_environment(&self, _environment: BTreeMap<String, String>) -> TrailResult<()> {
        Ok(())
    }

    async fn host_cameras(&self) -> TrailResult<Vec<AndroidEmulatorHostCamera>> {
        Ok(Vec::new())
    }

    async fn gps_fix(&self) -> TrailResult<(f64, f64)> {
        Ok((37.422, -122.084))
    }

    async fn set_gps_fix(&self, _latitude: f64, _longitude: f64) -> TrailResult<()> {
        Ok(())
    }

    async fn send_fingerprint(&self, _finger_id: i64, _touching: bool) -> TrailResult<()> {
        Ok(())
    }

    async fn set_sensor(&self, _sensor: AndroidEmulatorSensor, _values: Vec<f32>) -> TrailResult<()> {
        Ok(())
    }

    async fn sensor_values(&self, _sensor: AndroidEmulatorSensor) -> TrailResult<Vec<f32>> {
        Ok(vec![0.0; 3])
    }

    async fn status(&self) -> TrailResult<AndroidEmulatorStatus> {
        Err(control_failure())
    }

    fn logcat(&self) -> ThrowingEventStream<AndroidEmulatorLogcatEntry, TrailError> {
        throwing_event_stream(Buffering::Unbounded).1
    }

    fn audio_packets(&self) -> ThrowingEventStream<AndroidEmulatorAudioPacket, TrailError> {
        throwing_event_stream(Buffering::Unbounded).1
    }
}

/// Answers with whatever target the test last chose.
pub(super) struct SettableLocator(Mutex<AndroidCameraEmulatorTarget>);

impl SettableLocator {
    pub(super) fn new(target: AndroidCameraEmulatorTarget) -> Arc<Self> {
        Arc::new(Self(Mutex::new(target)))
    }

    pub(super) fn set(&self, target: AndroidCameraEmulatorTarget) {
        *self.0.lock().unwrap() = target;
    }
}

impl AndroidCameraEmulatorLocating for SettableLocator {
    fn target(&self, _context: &ToolSessionContext) -> TrailResult<AndroidCameraEmulatorTarget> {
        Ok(self.0.lock().unwrap().clone())
    }
}

/// The host inventory: a grant the test can change, and the answer a prompt would give.
pub(super) struct FakeInventory {
    state: Mutex<HostCameraAuthorizationState>,
    grant: Option<HostCameraAuthorizationState>,
    entries: Vec<HostCameraInventoryEntry>,
    pub requests: Mutex<usize>,
}

impl FakeInventory {
    pub(super) fn new(
        state: HostCameraAuthorizationState,
        grant: Option<HostCameraAuthorizationState>,
        entries: Vec<HostCameraInventoryEntry>,
    ) -> Arc<Self> {
        Arc::new(Self { state: Mutex::new(state), grant, entries, requests: Mutex::new(0) })
    }

    /// The user changes the grant in System Settings.
    pub(super) fn change(&self, state: HostCameraAuthorizationState) {
        *self.state.lock().unwrap() = state;
    }
}

#[async_trait]
impl HostCameraInventory for FakeInventory {
    fn authorization(&self) -> HostCameraAuthorizationState {
        *self.state.lock().unwrap()
    }

    async fn request_authorization_if_needed(&self) -> HostCameraAuthorizationState {
        *self.requests.lock().unwrap() += 1;
        let mut state = self.state.lock().unwrap();
        if *state == HostCameraAuthorizationState::NotDetermined
            && let Some(grant) = self.grant
        {
            *state = grant;
        }
        *state
    }

    fn entries(&self) -> Vec<HostCameraInventoryEntry> {
        self.entries.clone()
    }
}

/// A camera prompt nobody answers: the request never returns.
pub(super) struct UnansweredInventory;

#[async_trait]
impl HostCameraInventory for UnansweredInventory {
    fn authorization(&self) -> HostCameraAuthorizationState {
        HostCameraAuthorizationState::NotDetermined
    }

    async fn request_authorization_if_needed(&self) -> HostCameraAuthorizationState {
        std::future::pending().await
    }

    fn entries(&self) -> Vec<HostCameraInventoryEntry> {
        Vec::new()
    }
}

pub(super) fn inventory_entry(id: &str, name: &str, kind: HostCameraKind) -> HostCameraInventoryEntry {
    HostCameraInventoryEntry { unique_id: id.to_owned(), name: name.to_owned(), kind }
}

pub(super) enum Target {
    /// Booted by Trail: the control shows the scene.
    Live(AndroidEmulatorCameraScene),
    /// Not running, or not booted by Trail: the scene is what `environment.ini` holds.
    Staged { camera_back: Option<&'static str>, scene: Option<AndroidEmulatorCameraScene> },
}

struct Wiring {
    control: Arc<CameraControl>,
    locator: Arc<SettableLocator>,
    environment_file: AndroidEmulatorEnvironmentFile,
    /// Without an explicit one, a staged target lists the same cameras through the host.
    inventory: Option<Arc<dyn HostCameraInventory>>,
}

fn wire(
    directory: &Path,
    target: Target,
    cameras: Vec<AndroidEmulatorHostCamera>,
    inventory: Option<Arc<dyn HostCameraInventory>>,
) -> Wiring {
    let avd_directory = directory.join("avd");
    std::fs::create_dir_all(&avd_directory).unwrap();
    let environment_file = AndroidEmulatorEnvironmentFile::new(&avd_directory);
    let staged_entries: Vec<_> =
        cameras.iter().map(|camera| inventory_entry(&camera.id, &camera.name, HostCameraKind::Unknown)).collect();
    let (control, resolved, inventory) = match target {
        Target::Live(scene) => {
            let control = CameraControl::new(scene, cameras);
            let resolved = AndroidCameraEmulatorTarget::Live {
                control: control.clone(),
                environment_file: environment_file.clone(),
            };
            (control, resolved, inventory)
        }
        Target::Staged { camera_back, scene } => {
            if let Some(scene) = &scene {
                environment_file.write(scene).unwrap();
            }
            let control = CameraControl::new(scene.unwrap_or(AndroidEmulatorCameraScene::Off), cameras);
            let resolved = AndroidCameraEmulatorTarget::Staged {
                camera_back: camera_back.map(str::to_owned),
                environment_file: environment_file.clone(),
            };
            let fixed: Arc<dyn HostCameraInventory> =
                FakeInventory::new(HostCameraAuthorizationState::Authorized, None, staged_entries);
            (control, resolved, inventory.or(Some(fixed)))
        }
    };
    Wiring { control, locator: SettableLocator::new(resolved), environment_file, inventory }
}

/// A registry over a fake Emulator, with every file inside the sandbox.
pub(super) struct RegistryFixture {
    pub directory: tempfile::TempDir,
    pub session: Session,
    pub control: Arc<CameraControl>,
    pub locator: Arc<SettableLocator>,
    pub environment_file: AndroidEmulatorEnvironmentFile,
    pub storage: AndroidCameraStorage,
    pub registry: AndroidCameraRegistry,
    pub preparer: Arc<FakeVideoPreparer>,
}

pub(super) fn sandboxed_storage(directory: &Path) -> AndroidCameraStorage {
    AndroidCameraStorage::with_interop_root(directory, CANVAS, &directory.join("interop")).unwrap()
}

impl RegistryFixture {
    pub(super) async fn new() -> Self {
        Self::with(Target::Live(AndroidEmulatorCameraScene::Off), default_host_cameras(), None).await
    }

    pub(super) async fn staged() -> Self {
        Self::with(Target::Staged { camera_back: None, scene: None }, default_host_cameras(), None).await
    }

    pub(super) async fn with(
        target: Target,
        cameras: Vec<AndroidEmulatorHostCamera>,
        inventory: Option<Arc<dyn HostCameraInventory>>,
    ) -> Self {
        let directory = sandbox();
        let wiring = wire(directory.path(), target, cameras, inventory);
        let storage = sandboxed_storage(directory.path());
        let preparer = Arc::new(FakeVideoPreparer::default());
        let registry = AndroidCameraRegistry::with_storage(storage.clone(), wiring.locator.clone())
            .host_camera_inventory(wiring.inventory)
            .video_preparer(preparer.clone());
        Self {
            session: Session::open().await,
            control: wiring.control,
            locator: wiring.locator,
            environment_file: wiring.environment_file,
            storage,
            registry,
            preparer,
            directory,
        }
    }

    pub(super) fn context(&self) -> ToolSessionContext {
        self.session.context()
    }

    /// Writes a small solid PNG and returns the image source reading it.
    pub(super) fn image(&self, name: &str, background: AndroidCameraBackground) -> CameraSource {
        let path = self.directory.path().join(name);
        std::fs::write(&path, solid(8, 8, background)).unwrap();
        file_source(CameraSourceKind::Image, &path, CameraSourceFit::Contain)
    }

    pub(super) fn video(&self, fit: CameraSourceFit) -> CameraSource {
        let path = self.directory.path().join("clip.mp4");
        if !path.exists() {
            std::fs::write(&path, [0, 1, 2]).unwrap();
        }
        file_source(CameraSourceKind::Video, &path, fit)
    }

    /// The prepared video the Emulator scene reads, from the last set.
    pub(super) fn prepared_video(&self) -> Option<PathBuf> {
        self.control.scene_modes().last()?.strip_prefix("videofile:").map(PathBuf::from)
    }
}

/// The Emulator provider over a fake control and a scripted adb.
pub(super) struct ProviderFixture {
    pub _directory: tempfile::TempDir,
    pub session: Session,
    pub control: Arc<CameraControl>,
    pub adb: Arc<FakeAdb>,
    pub provider: AndroidEmulatorToolsProvider,
}

impl ProviderFixture {
    pub(super) async fn new() -> Self {
        Self::with(Target::Live(AndroidEmulatorCameraScene::Off), default_host_cameras(), None).await
    }

    pub(super) async fn with(
        target: Target,
        cameras: Vec<AndroidEmulatorHostCamera>,
        inventory: Option<Arc<dyn HostCameraInventory>>,
    ) -> Self {
        let directory = sandbox();
        let wiring = wire(directory.path(), target, cameras, inventory);
        let data = directory.path().join("data");
        let configuration = AndroidEmulatorConfiguration::new(&data, &data, &data);
        let adb = FakeAdb::new();
        let mut provider = AndroidEmulatorPlatform::with_resolution(
            configuration,
            Ok(host_tools()),
            adb.clone(),
            wiring.locator.clone(),
        )
        .with_camera_host(wiring.inventory, Arc::new(FakeVideoPreparer::default()))
        .unwrap();
        provider.device_changes = no_device_changes();
        Self { _directory: directory, session: Session::open().await, control: wiring.control, adb, provider }
    }

    pub(super) fn context(&self) -> ToolSessionContext {
        self.session.context()
    }
}
