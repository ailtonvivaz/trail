//! A scripted adb, a Session over a fake Android connection and the Emulator provider on both.

use std::collections::{BTreeMap, HashMap, VecDeque};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use trail_android::command::{
    AndroidCommand, CommandError, CommandErrorKind, CommandResult, CommandRunner, CommandTermination,
};
use trail_android::tooling::{
    HostTool, HostToolResolution, HostToolResolutionError, HostToolSource, ResolutionErrorKind, ResolvedHostTool,
};
use trail_android_control::{
    AndroidEmulatorAudioPacket, AndroidEmulatorControlling, AndroidEmulatorHostCamera, AndroidEmulatorLogcatEntry,
    AndroidEmulatorSensor, AndroidEmulatorStatus,
};
use trail_android_emulator::{AndroidEmulatorConfiguration, AndroidEmulatorEnvironmentFile};
use trail_android_runner::{
    AndroidRunnerClipboardToolsConnection, AndroidRunnerRegionalSupported, AndroidRunnerRegionalToolsConnection,
};
use trail_base::{
    Buffering, Capabilities, CapabilityRequest, DeviceId, DeviceNamespace, EventStream, ThrowingEventStream,
    TrailError, TrailErrorCode, TrailResult, throwing_event_stream,
};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceDiscoveryProvider, DeviceLocationChangeObserving, DeviceObservedState,
};
use trail_location::LocationAppliedStateStore;
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, GenerationToken, SessionClientKind, SessionOwnerRequest, SessionReadiness,
    SessionSetupFailure, SessionTeardownReport,
};
use trail_session::{
    RuntimeCoordinator, RuntimeCoordinatorConfiguration, RuntimePolicy, SessionAdapter, SessionHandle,
};
use trail_tools::{ToolProvider, ToolSessionContext, TrailToolbox};

use crate::{
    AndroidCameraEmulatorLocating, AndroidCameraEmulatorTarget, AndroidEmulatorPlatform, AndroidEmulatorToolsProvider,
    no_device_changes,
};

pub(super) const AVD: &str = "Pixel_9_API_36";
pub(super) const SERIAL: &str = "emulator-5554";
pub(super) const BOOT: &str = "123e4567-e89b-42d3-a456-426614174000";
pub(super) const OTHER_BOOT: &str = "223e4567-e89b-42d3-a456-426614174000";

#[derive(Debug, Clone)]
pub(super) enum Outcome {
    Exit(i32, String, String),
    TimedOut,
    Failed,
}

pub(super) fn output(text: &str) -> Outcome {
    Outcome::Exit(0, text.to_owned(), String::new())
}

pub(super) fn exit(code: i32, stdout: &str, stderr: &str) -> Outcome {
    Outcome::Exit(code, stdout.to_owned(), stderr.to_owned())
}

/// `adb -s <serial> <words>`.
pub(super) fn on_device(words: &[&str]) -> Vec<String> {
    ["-s", SERIAL].iter().chain(words).map(|word| (*word).to_owned()).collect()
}

/// An adb that answers instance resolution for one booted emulator, then what each test scripts:
/// every command pops its next answer, and the last one stays.
#[derive(Default)]
pub(super) struct FakeAdb {
    responses: Mutex<HashMap<Vec<String>, VecDeque<Outcome>>>,
    commands: Mutex<Vec<AndroidCommand>>,
}

impl FakeAdb {
    pub(super) fn new() -> Arc<Self> {
        let adb = Arc::new(Self::default());
        adb.script(
            vec!["devices".into(), "-l".into()],
            [output(&format!("List of devices attached\n{SERIAL}\tdevice transport_id:1\n"))],
        );
        adb.script(on_device(&["emu", "avd", "name"]), [output(&format!("{AVD}\nOK\n"))]);
        adb.script(on_device(&["shell", "getprop", "sys.boot_completed"]), [output("1\n")]);
        adb.boot_identities(&[BOOT]);
        adb
    }

    pub(super) fn script(&self, arguments: Vec<String>, outcomes: impl IntoIterator<Item = Outcome>) {
        self.responses.lock().unwrap().insert(arguments, outcomes.into_iter().collect());
    }

    pub(super) fn boot_identities(&self, identities: &[&str]) {
        self.script(
            on_device(&["shell", "cat", "/proc/sys/kernel/random/boot_id"]),
            identities.iter().map(|identity| output(&format!("{identity}\n"))),
        );
    }

    /// Everything run so far, `am get-current-user` left out: tests read the commands that act.
    pub(super) fn commands(&self) -> Vec<AndroidCommand> {
        self.commands.lock().unwrap().clone()
    }

    pub(super) fn arguments(&self) -> Vec<Vec<String>> {
        self.commands().into_iter().map(|command| command.arguments).collect()
    }

    pub(super) fn count(&self, arguments: &[String]) -> usize {
        self.arguments().iter().filter(|ran| ran.as_slice() == arguments).count()
    }
}

impl CommandRunner for FakeAdb {
    async fn run(&self, command: AndroidCommand, _timeout: std::time::Duration) -> Result<CommandResult, CommandError> {
        let success = |text: &str| CommandResult {
            termination: CommandTermination::Exited(0),
            standard_output: text.to_owned(),
            standard_error: String::new(),
        };
        if command.arguments.ends_with(&["am".to_owned(), "get-current-user".to_owned()]) {
            return Ok(success("0\n"));
        }
        self.commands.lock().unwrap().push(command.clone());
        let outcome = self
            .responses
            .lock()
            .unwrap()
            .get_mut(&command.arguments)
            .and_then(|queue| if queue.len() > 1 { queue.pop_front() } else { queue.front().cloned() });
        match outcome {
            None => Ok(success("")),
            Some(Outcome::Exit(code, standard_output, standard_error)) => {
                Ok(CommandResult { termination: CommandTermination::Exited(code), standard_output, standard_error })
            }
            Some(Outcome::TimedOut) => Err(CommandError::new(CommandErrorKind::TimedOut, &command, None)),
            Some(Outcome::Failed) => Err(CommandError::new(CommandErrorKind::SubprocessFailed, &command, None)),
        }
    }
}

pub(super) fn host_tools() -> HostToolResolution {
    let tool = |tool, path: &str| ResolvedHostTool {
        tool,
        executable_path: path.into(),
        source: HostToolSource::ExplicitOverride,
        search_attempts: Vec::new(),
    };
    HostToolResolution { adb: tool(HostTool::Adb, "/test/adb"), emulator: tool(HostTool::Emulator, "/test/emulator") }
}

/// The Emulator's control endpoint as a test decides it: `None` is an Emulator Trail did not start.
pub(super) struct FakeLocator(pub Option<Arc<dyn AndroidEmulatorControlling>>);

impl AndroidCameraEmulatorLocating for FakeLocator {
    fn target(&self, _context: &ToolSessionContext) -> TrailResult<AndroidCameraEmulatorTarget> {
        let environment_file = AndroidEmulatorEnvironmentFile::new(&std::env::temp_dir().join("trail-tools-tests.avd"));
        Ok(match &self.0 {
            Some(control) => AndroidCameraEmulatorTarget::Live { control: control.clone(), environment_file },
            None => AndroidCameraEmulatorTarget::Staged { camera_back: None, environment_file },
        })
    }
}

pub(super) fn configuration() -> AndroidEmulatorConfiguration {
    let directory = std::env::temp_dir().join("trail-tools-tests");
    AndroidEmulatorConfiguration::new(&directory, &directory, &directory)
}

pub(super) fn provider_with(
    adb: Arc<FakeAdb>,
    control: Option<Arc<dyn AndroidEmulatorControlling>>,
) -> AndroidEmulatorToolsProvider {
    let mut provider = AndroidEmulatorPlatform::with_resolution(
        configuration(),
        Ok(host_tools()),
        adb,
        Arc::new(FakeLocator(control)),
    );
    provider.device_changes = no_device_changes();
    provider
}

pub(super) fn provider(adb: Arc<FakeAdb>) -> AndroidEmulatorToolsProvider {
    provider_with(adb, None)
}

/// A provider on a computer with no Android SDK.
pub(super) fn provider_without_sdk() -> AndroidEmulatorToolsProvider {
    let error = HostToolResolutionError {
        kind: ResolutionErrorKind::ToolNotFound,
        tool: HostTool::Adb,
        message: "adb was not found.".to_owned(),
        search_attempts: Vec::new(),
    };
    AndroidEmulatorPlatform::with_resolution(configuration(), Err(error), FakeAdb::new(), Arc::new(FakeLocator(None)))
}

pub(super) fn toolbox(provider: AndroidEmulatorToolsProvider) -> TrailToolbox {
    let providers: Vec<Arc<dyn ToolProvider>> = vec![Arc::new(provider)];
    TrailToolbox::new(providers, Arc::new(LocationAppliedStateStore::new(None))).unwrap()
}

/// The Runner of the fake Session: a clipboard and the language calls.
pub(super) struct FakeRunner {
    pub clipboard: Mutex<String>,
    pub write_count_adjustment: usize,
    pub locales: Mutex<Vec<String>>,
    pub locale_writes: Mutex<Vec<Vec<String>>>,
    pub regional_supported: bool,
    pub supported_lists: Option<AndroidRunnerRegionalSupported>,
    /// The guest's location signals, one stream for each time they are opened.
    pub location_changes: Mutex<Vec<EventStream<()>>>,
}

impl Default for FakeRunner {
    fn default() -> Self {
        Self {
            clipboard: Mutex::new("seed".to_owned()),
            write_count_adjustment: 0,
            locales: Mutex::new(vec!["en-US".to_owned()]),
            locale_writes: Mutex::default(),
            regional_supported: true,
            supported_lists: None,
            location_changes: Mutex::default(),
        }
    }
}

#[async_trait]
impl AndroidRunnerClipboardToolsConnection for FakeRunner {
    async fn read_clipboard(&self) -> TrailResult<String> {
        Ok(self.clipboard.lock().unwrap().clone())
    }

    async fn write_clipboard(&self, text: String) -> TrailResult<usize> {
        let count = text.len() + self.write_count_adjustment;
        *self.clipboard.lock().unwrap() = text;
        Ok(count)
    }
}

#[async_trait]
impl AndroidRunnerRegionalToolsConnection for FakeRunner {
    async fn supports_regional_tools(&self) -> TrailResult<bool> {
        Ok(self.regional_supported)
    }

    async fn read_locales(&self) -> TrailResult<Vec<String>> {
        Ok(self.locales.lock().unwrap().clone())
    }

    async fn write_locales(&self, languages: Vec<String>) -> TrailResult<Vec<String>> {
        self.locale_writes.lock().unwrap().push(languages.clone());
        *self.locales.lock().unwrap() = languages.clone();
        Ok(languages)
    }

    async fn read_supported_regional(&self) -> TrailResult<AndroidRunnerRegionalSupported> {
        self.supported_lists
            .clone()
            .ok_or_else(|| TrailError::new(TrailErrorCode::CapabilityUnavailable, "No supported lists."))
    }
}

struct FakeConnection(Arc<FakeRunner>);

impl Capabilities for FakeConnection {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn AndroidRunnerClipboardToolsConnection>(|| self.0.clone());
        request.offer::<dyn AndroidRunnerRegionalToolsConnection>(|| self.0.clone());
        request.offer::<dyn DeviceLocationChangeObserving>(|| self.clone());
    }
}

#[async_trait]
impl DeviceSessionConnection for FakeConnection {
    async fn ping(&self) -> TrailResult<()> {
        Ok(())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }
}

#[async_trait]
impl DeviceLocationChangeObserving for FakeConnection {
    async fn device_location_changes(&self) -> TrailResult<EventStream<()>> {
        self.0
            .location_changes
            .lock()
            .unwrap()
            .pop()
            .ok_or_else(|| TrailError::new(TrailErrorCode::CapabilityUnavailable, "No location signal."))
    }
}

struct FakeAdapter {
    device: DeviceDescriptor,
    connection: Arc<dyn DeviceSessionConnection>,
}

impl Capabilities for FakeAdapter {}

#[async_trait]
impl DeviceDiscoveryProvider for FakeAdapter {
    fn adapter_id(&self) -> String {
        "android-tools-tests".to_owned()
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        Ok(vec![self.device.clone()])
    }
}

#[async_trait]
impl SessionAdapter for FakeAdapter {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::AndroidEmulator
    }

    async fn resolve_device(&self, _device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        Ok(self.device.clone())
    }

    async fn create_session(
        &self,
        _device: &DeviceDescriptor,
        _token: &GenerationToken,
        _policy: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        Ok(self.connection.clone())
    }

    async fn recover_session_absence(&self, _device_id: &DeviceId) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }

    async fn shutdown_adapter(&self) -> Vec<CleanupFailure> {
        Vec::new()
    }
}

/// One open Session on the fake emulator.
pub(super) struct Session {
    /// Kept so the Session lives as long as the test holds it.
    pub _runtime: Arc<RuntimeCoordinator>,
    pub handle: SessionHandle,
    pub runner: Arc<FakeRunner>,
}

impl Session {
    pub(super) async fn open() -> Self {
        Self::open_with(FakeRunner::default()).await
    }

    pub(super) async fn open_with(runner: FakeRunner) -> Self {
        let runner = Arc::new(runner);
        Self::open_over(Arc::new(FakeConnection(runner.clone())), runner).await
    }

    /// A Session over a test's own connection; `runner` then serves nothing.
    pub(super) async fn open_connection(connection: Arc<dyn DeviceSessionConnection>) -> Self {
        Self::open_over(connection, Arc::default()).await
    }

    async fn open_over(connection: Arc<dyn DeviceSessionConnection>, runner: Arc<FakeRunner>) -> Self {
        let device_id = DeviceId::new(DeviceNamespace::AndroidEmulator, AVD).unwrap();
        let mut init =
            DeviceDescriptorInit::new(device_id.clone(), "Pixel 9", "Android 16", DeviceObservedState::Started, 1);
        init.boot_identity = Some(BOOT.to_owned());
        init.session_readiness = SessionReadiness::Ready;
        let adapter = FakeAdapter { device: DeviceDescriptor::new(init).unwrap(), connection };
        let runtime = RuntimeCoordinator::new(RuntimeCoordinatorConfiguration::new(
            "android-tools-tests",
            vec![Arc::new(adapter)],
        ))
        .unwrap();
        let owner = SessionOwnerRequest::new(
            SessionClientKind::Test,
            "android-tools-tests",
            "tools.test",
            "android-tools-tests",
            None,
        )
        .unwrap();
        let handle = runtime.open_session(&device_id, &owner).await.unwrap();
        Self { _runtime: runtime, handle, runner }
    }

    pub(super) fn context(&self) -> ToolSessionContext {
        ToolSessionContext::new(self.handle.access())
    }

    /// The generation was retired: it refuses further access.
    pub(super) async fn assert_retired(&self) {
        let error = self.handle.access().ping().await.unwrap_err();
        assert_eq!(error.code, TrailErrorCode::SessionStale);
    }
}

/// The Emulator's GPS over its control endpoint; nothing else is served.
#[derive(Default)]
pub(super) struct FakeControl {
    pub fix: Mutex<(f64, f64)>,
    pub gps_sets: Mutex<Vec<(f64, f64)>>,
}

fn unserved() -> TrailError {
    TrailError::new(TrailErrorCode::Internal, "The fake control does not serve this call.")
}

#[async_trait]
impl AndroidEmulatorControlling for FakeControl {
    async fn environment(&self) -> TrailResult<BTreeMap<String, String>> {
        Err(unserved())
    }

    async fn set_environment(&self, _environment: BTreeMap<String, String>) -> TrailResult<()> {
        Err(unserved())
    }

    async fn host_cameras(&self) -> TrailResult<Vec<AndroidEmulatorHostCamera>> {
        Err(unserved())
    }

    async fn gps_fix(&self) -> TrailResult<(f64, f64)> {
        Ok(*self.fix.lock().unwrap())
    }

    async fn set_gps_fix(&self, latitude: f64, longitude: f64) -> TrailResult<()> {
        self.gps_sets.lock().unwrap().push((latitude, longitude));
        *self.fix.lock().unwrap() = (latitude, longitude);
        Ok(())
    }

    async fn send_fingerprint(&self, _finger_id: i64, _touching: bool) -> TrailResult<()> {
        Err(unserved())
    }

    async fn set_sensor(&self, _sensor: AndroidEmulatorSensor, _values: Vec<f32>) -> TrailResult<()> {
        Err(unserved())
    }

    async fn sensor_values(&self, _sensor: AndroidEmulatorSensor) -> TrailResult<Vec<f32>> {
        Err(unserved())
    }

    async fn status(&self) -> TrailResult<AndroidEmulatorStatus> {
        Err(unserved())
    }

    fn logcat(&self) -> ThrowingEventStream<AndroidEmulatorLogcatEntry, TrailError> {
        throwing_event_stream(Buffering::Unbounded).1
    }

    fn audio_packets(&self) -> ThrowingEventStream<AndroidEmulatorAudioPacket, TrailError> {
        throwing_event_stream(Buffering::Unbounded).1
    }
}
