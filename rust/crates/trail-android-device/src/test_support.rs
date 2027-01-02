//! Fakes shared by the unit tests of this crate: the adb shell, the Runner, the mirror and a
//! Session connection made of them. Nothing here reaches adb, a device or the network.

use std::collections::HashSet;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use futures_util::FutureExt as _;
use tokio::sync::Notify;
use trail_android::adb::{AdbServerError, parse_device_list};
use trail_android::command::{
    AndroidCommand, CommandError, CommandErrorKind, CommandResult, CommandRunner, CommandTermination,
};
use trail_android::{AndroidApplicationContextProvider, AndroidApplicationProvider, AndroidTalkBackObservation};
use trail_android_runner::{
    AndroidRunnerClipboardToolsConnection, AndroidRunnerFusedMockLocationConnection, AndroidRunnerFusedMockResult,
    AndroidRunnerGenerationState, AndroidRunnerOutputConnection, AndroidRunnerProcessSupervisor, AndroidRunnerPush,
    AndroidRunnerPushConnection, AndroidRunnerRecoverableConnection, AndroidRunnerSessionCapabilityConnection,
    AndroidRunnerSessionCleanup, AndroidSubprocessRunnerProcessExecutor,
};
use trail_android_stream::{AndroidGeometryResolver, AndroidScreenStreamHubbing, AndroidStreamControlTarget};
use trail_base::{
    Buffering, Capabilities, CapabilityRequest, ContinuousRuntimeClock, DeviceId, DeviceNamespace, EventSender,
    EventStream, TrailError, TrailErrorCode, TrailResult, event_stream,
};
use trail_runtime::{
    DeviceSessionConnection, GenerationToken, InputConnection, InteractivePointerContact, InteractivePointerEvent,
    InteractivePointerPhase, NormalizedPoint, PerceptionRequest, PhysicalInputAction, PlatformActionResult,
    PlatformInputAction, PlatformInputActionRequest, PlatformPerceptionObservation,
    PlatformVisualObservationSubscription, ScreenGeometry, ScreenPixelSize, ScreenRect, SessionTeardownReport,
};
use trail_stream::PlatformScreenStreamSubscription;

use crate::{
    AndroidDeviceIdentity, AndroidDeviceSessionConnection, AndroidDeviceSessionConnectionParts,
    AndroidDeviceShellRunning, AndroidKeyguardObservation, AndroidPhysicalDeviceInventory,
    AndroidPhysicalDeviceObservation,
};

pub(crate) const SERIAL: &str = "TESTSERIAL01";
pub(crate) const APPLICATION: &str = "com.example.app";

/// Lines a phone prints for the keyguard read, one per dumpsys.
pub(crate) const UNLOCKED_KEYGUARD: &str = "    isKeyguardShowing=false\n User \"Owner\" (id=0, flags=0x4c13) (current): \
     trustState=UNTRUSTED, trustManaged=0, deviceLocked=0, isActiveUnlockRunning=0\n\
     @@trail-keyguard:power\n  mWakefulness=Awake\n";

pub(crate) const LOCKED_KEYGUARD: &str = "    isKeyguardShowing=true\n User \"Owner\" (id=0, flags=0x4c13) (current): \
     trustState=UNTRUSTED, trustManaged=0, deviceLocked=1, isActiveUnlockRunning=0\n\
     @@trail-keyguard:power\n  mWakefulness=Dozing\n";

pub(crate) fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Lets the spawned tasks run until `condition` holds.
pub(crate) async fn eventually(condition: impl Fn() -> bool) {
    tokio::time::timeout(Duration::from_secs(10), async {
        while !condition() {
            tokio::task::yield_now().await;
        }
    })
    .await
    .expect("the condition never held");
}

pub(crate) fn exited(
    code: i32,
    standard_output: impl Into<String>,
    standard_error: impl Into<String>,
) -> CommandResult {
    CommandResult {
        termination: CommandTermination::Exited(code),
        standard_output: standard_output.into(),
        standard_error: standard_error.into(),
    }
}

pub(crate) fn moto() -> AndroidDeviceIdentity {
    AndroidDeviceIdentity {
        serial_number: SERIAL.to_owned(),
        manufacturer: "motorola".to_owned(),
        model: "moto g54 5G".to_owned(),
        release_version: "15".to_owned(),
        sdk_level: Some(35),
        ..AndroidDeviceIdentity::default()
    }
}

pub(crate) fn observations(
    text: &str,
    identities: &[(&str, AndroidDeviceIdentity)],
) -> Vec<AndroidPhysicalDeviceObservation> {
    let identities = identities.iter().map(|(serial, identity)| ((*serial).to_owned(), identity.clone())).collect();
    AndroidPhysicalDeviceInventory::observe(&parse_device_list(text), &identities)
}

pub(crate) fn observe(text: &str, identities: &[(&str, AndroidDeviceIdentity)]) -> AndroidPhysicalDeviceObservation {
    observations(text, identities).into_iter().next().expect("a device")
}

pub(crate) fn device_id() -> DeviceId {
    DeviceId::new(DeviceNamespace::AndroidDevice, SERIAL).expect("a device id")
}

// The adb shell

struct ShellState {
    keyguard: String,
    keyguard_reads: usize,
    /// `sys.user.0.ce_available`: "false" right after a boot, before the first unlock.
    user_storage: String,
    socket_commands: Vec<String>,
    reboot_serials: Vec<String>,
    /// The reboot takes the connection down before adb hears back.
    reboot_goes_unanswered: bool,
    boot_completed: String,
    command_log: Vec<Vec<String>>,
    /// adb serials that no longer exist: a command addressed to one fails like `adb -s` would.
    gone_serials: HashSet<String>,
    /// What the TalkBack settings read prints; empty reads as off.
    talkback_settings: String,
    holds_reads: bool,
    read_parked: bool,
}

/// Answers the adb shell reads the Session makes; the keyguard answer can change mid-test.
pub(crate) struct DeviceShell {
    state: Mutex<ShellState>,
    release: Notify,
}

impl DeviceShell {
    pub(crate) fn new() -> Arc<Self> {
        Arc::new(Self {
            state: Mutex::new(ShellState {
                keyguard: UNLOCKED_KEYGUARD.to_owned(),
                keyguard_reads: 0,
                user_storage: "true".to_owned(),
                socket_commands: Vec::new(),
                reboot_serials: Vec::new(),
                reboot_goes_unanswered: false,
                boot_completed: "1".to_owned(),
                command_log: Vec::new(),
                gone_serials: HashSet::new(),
                talkback_settings: String::new(),
                holds_reads: false,
                read_parked: false,
            }),
            release: Notify::new(),
        })
    }

    pub(crate) fn set_keyguard(&self, output: &str) {
        lock(&self.state).keyguard = output.to_owned();
    }

    pub(crate) fn keyguard_reads(&self) -> usize {
        lock(&self.state).keyguard_reads
    }

    pub(crate) fn set_user_storage(&self, value: &str) {
        lock(&self.state).user_storage = value.to_owned();
    }

    pub(crate) fn set_boot_completed(&self, value: &str) {
        lock(&self.state).boot_completed = value.to_owned();
    }

    pub(crate) fn set_gone(&self, serials: &[&str]) {
        lock(&self.state).gone_serials = serials.iter().map(|serial| (*serial).to_owned()).collect();
    }

    pub(crate) fn turn_talkback_on(&self) {
        lock(&self.state).talkback_settings =
            "com.google.android.marvin.talkback/com.google.android.marvin.talkback.TalkBackService\n1\n1\n".to_owned();
    }

    pub(crate) fn record_socket(&self, command: String) {
        lock(&self.state).socket_commands.push(command);
    }

    pub(crate) fn socket_commands(&self) -> Vec<String> {
        lock(&self.state).socket_commands.clone()
    }

    pub(crate) fn reboot_serials(&self) -> Vec<String> {
        lock(&self.state).reboot_serials.clone()
    }

    pub(crate) fn leave_reboot_unanswered(&self) {
        lock(&self.state).reboot_goes_unanswered = true;
    }

    pub(crate) fn command_log(&self) -> Vec<Vec<String>> {
        lock(&self.state).command_log.clone()
    }

    /// While on, a keyguard read parks (after counting itself) until `release_read`.
    pub(crate) fn hold_reads(&self, value: bool) {
        lock(&self.state).holds_reads = value;
    }

    pub(crate) fn is_read_parked(&self) -> bool {
        lock(&self.state).read_parked
    }

    pub(crate) fn release_read(&self) {
        self.release.notify_one();
    }
}

impl CommandRunner for DeviceShell {
    async fn run(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        let arguments = command.arguments.clone();
        let has = |word: &str| arguments.iter().any(|argument| argument == word);
        let (answer, parks) = {
            let mut state = lock(&self.state);
            state.command_log.push(arguments.clone());
            if arguments.first().is_some_and(|first| first == "-s")
                && arguments.get(1).is_some_and(|serial| state.gone_serials.contains(serial))
            {
                return Ok(exited(1, "", format!("error: device '{}' not found", arguments[1])));
            }
            let mut parks = false;
            let answer = if has(AndroidKeyguardObservation::SHELL_SCRIPT) {
                state.keyguard_reads += 1;
                parks = state.holds_reads;
                state.read_parked = parks;
                state.keyguard.clone()
            } else if has(&AndroidApplicationContextProvider::reconcile_script()) {
                "  topResumedActivity=ActivityRecord{881b55b u0 com.example.app/.MainActivity} t33}\n".to_owned()
            } else if has(&AndroidTalkBackObservation::shell_script()) {
                state.talkback_settings.clone()
            } else if has("resolve-activity") {
                "priority=0\ncom.motorola.launcher3/.Launcher\n".to_owned()
            } else if has("sys.user.0.ce_available") {
                format!("{}\n", state.user_storage)
            } else if has("sys.boot_completed") {
                format!("{}\n", state.boot_completed)
            } else if arguments.last().is_some_and(|last| last == "reboot") && has("-s") {
                let serial = arguments.iter().position(|argument| argument == "-s").map(|index| index + 1);
                if let Some(serial) = serial.and_then(|index| arguments.get(index)) {
                    state.reboot_serials.push(serial.clone());
                }
                if state.reboot_goes_unanswered {
                    return Err(CommandError::new(CommandErrorKind::TimedOut, &command, None));
                }
                String::new()
            } else if has("pidof") {
                return Ok(exited(1, "", ""));
            } else {
                String::new()
            };
            (answer, parks)
        };
        if parks {
            self.release.notified().await;
            lock(&self.state).read_parked = false;
        }
        Ok(exited(0, answer, ""))
    }
}

/// A shell through the adb server that no test expects to be asked.
pub(crate) struct NoDeviceShell;

#[async_trait]
impl AndroidDeviceShellRunning for NoDeviceShell {
    async fn run(&self, _adb_serial: &str, _command: &str, _timeout: Duration) -> Result<String, AdbServerError> {
        Err(AdbServerError::ServerUnavailable { port: 5037 })
    }
}

// The Runner

#[derive(Default)]
struct RunnerState {
    clipboard_text: String,
    clipboard_write_failure: Option<TrailError>,
    fused_mock_calls: Vec<String>,
    fused_mock_failure: Option<TrailError>,
    inputs: Vec<PlatformInputAction>,
    refuses_typing: bool,
    socket_closed: bool,
    input_failure: Option<TrailError>,
    pointer_events: Vec<InteractivePointerEvent>,
    changes: Option<EventSender<()>>,
    settings_changes: Option<EventSender<()>>,
}

/// A Runner that answers and records input, and pushes screen changes on demand.
#[derive(Default)]
pub(crate) struct FakeRunner {
    state: Mutex<RunnerState>,
    perceptions: AtomicUsize,
}

impl FakeRunner {
    pub(crate) fn new() -> Arc<Self> {
        Arc::default()
    }

    pub(crate) fn clipboard_text(&self) -> String {
        lock(&self.state).clipboard_text.clone()
    }

    pub(crate) fn fail_clipboard_write(&self, error: TrailError) {
        lock(&self.state).clipboard_write_failure = Some(error);
    }

    pub(crate) fn fused_mock_calls(&self) -> Vec<String> {
        lock(&self.state).fused_mock_calls.clone()
    }

    pub(crate) fn fail_fused_mock(&self, error: TrailError) {
        lock(&self.state).fused_mock_failure = Some(error);
    }

    pub(crate) fn inputs(&self) -> Vec<PlatformInputAction> {
        lock(&self.state).inputs.clone()
    }

    pub(crate) fn perceptions(&self) -> usize {
        self.perceptions.load(Ordering::SeqCst)
    }

    /// Like the keyguard's PIN entry: no editable field for accessibility typing.
    pub(crate) fn set_refuses_typing(&self) {
        lock(&self.state).refuses_typing = true;
    }

    /// The cable came out: the Runner's socket answers nothing any more.
    pub(crate) fn close_socket(&self) {
        lock(&self.state).socket_closed = true;
    }

    pub(crate) fn fail_inputs(&self, error: TrailError) {
        lock(&self.state).input_failure = Some(error);
    }

    pub(crate) fn pointer_events(&self) -> Vec<InteractivePointerEvent> {
        lock(&self.state).pointer_events.clone()
    }

    pub(crate) fn push_screen_change(&self) {
        if let Some(changes) = &lock(&self.state).changes {
            changes.send(());
        }
    }

    pub(crate) fn is_subscribed(&self) -> bool {
        lock(&self.state).changes.is_some()
    }

    pub(crate) fn push_settings_change(&self) {
        if let Some(changes) = &lock(&self.state).settings_changes {
            changes.send(());
        }
    }

    pub(crate) fn is_subscribed_to_settings(&self) -> bool {
        lock(&self.state).settings_changes.is_some()
    }

    pub(crate) fn end_settings_push(&self) {
        if let Some(changes) = &lock(&self.state).settings_changes {
            changes.finish();
        }
    }

    fn require_socket(&self) -> TrailResult<()> {
        if lock(&self.state).socket_closed {
            return Err(TrailError::new(
                TrailErrorCode::RunnerUnavailable,
                "The Android Runner TCP connection closed unexpectedly.",
            ));
        }
        Ok(())
    }
}

impl Capabilities for FakeRunner {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request
            .offer::<dyn AndroidRunnerPushConnection>(|| self.clone())
            .offer::<dyn AndroidRunnerFusedMockLocationConnection>(|| self.clone())
            .offer::<dyn AndroidRunnerClipboardToolsConnection>(|| self.clone());
    }
}

#[async_trait]
impl DeviceSessionConnection for FakeRunner {
    async fn ping(&self) -> TrailResult<()> {
        self.require_socket()
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        SessionTeardownReport::clean()
    }
}

#[async_trait]
impl AndroidRunnerRecoverableConnection for FakeRunner {
    async fn recover_absence(&self) -> SessionTeardownReport {
        SessionTeardownReport::clean()
    }
}

#[async_trait]
impl AndroidRunnerOutputConnection for FakeRunner {
    async fn screen_geometry(&self) -> TrailResult<ScreenGeometry> {
        let viewport = ScreenRect::new(0.0, 0.0, 432.0, 960.0)?;
        ScreenGeometry::new(viewport, None, 2.5, None, None, None)
    }

    async fn capture_perception(&self, _request: PerceptionRequest) -> TrailResult<PlatformPerceptionObservation> {
        self.perceptions.fetch_add(1, Ordering::SeqCst);
        Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "not in this fake"))
    }
}

#[async_trait]
impl InputConnection for FakeRunner {
    async fn perform_input(&self, request: PlatformInputActionRequest) -> TrailResult<PlatformActionResult> {
        self.require_socket()?;
        let mut state = lock(&self.state);
        if let Some(error) = &state.input_failure {
            return Err(error.clone());
        }
        if state.refuses_typing
            && matches!(request.action, PlatformInputAction::Physical(PhysicalInputAction::TypeFocused { .. }))
        {
            return Err(TrailError::new(TrailErrorCode::TargetNotActionable, "no focused editable field"));
        }
        state.inputs.push(request.action);
        Ok(PlatformActionResult {
            resolution: None,
            resolution_nanoseconds: 0,
            dispatch_nanoseconds: 1,
            touches: Vec::new(),
        })
    }

    async fn perform_interactive_pointer(&self, event: InteractivePointerEvent) -> TrailResult<()> {
        lock(&self.state).pointer_events.push(event);
        Ok(())
    }
}

impl AndroidRunnerSessionCapabilityConnection for FakeRunner {}

#[async_trait]
impl AndroidRunnerPushConnection for FakeRunner {
    async fn pushes(&self, push: AndroidRunnerPush) -> TrailResult<EventStream<()>> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let mut state = lock(&self.state);
        match push {
            AndroidRunnerPush::UiChanged => state.changes = Some(sender),
            AndroidRunnerPush::SettingsChanged => state.settings_changes = Some(sender),
            _ => sender.finish(),
        }
        Ok(stream)
    }
}

#[async_trait]
impl AndroidRunnerFusedMockLocationConnection for FakeRunner {
    async fn set_fused_mock_location(
        &self,
        latitude: f64,
        longitude: f64,
    ) -> TrailResult<AndroidRunnerFusedMockResult> {
        let mut state = lock(&self.state);
        if let Some(error) = &state.fused_mock_failure {
            return Err(error.clone());
        }
        state.fused_mock_calls.push(format!("set {latitude},{longitude}"));
        Ok(AndroidRunnerFusedMockResult { active: true, reason: None })
    }

    async fn clear_fused_mock_location(&self) -> TrailResult<AndroidRunnerFusedMockResult> {
        let mut state = lock(&self.state);
        if let Some(error) = &state.fused_mock_failure {
            return Err(error.clone());
        }
        state.fused_mock_calls.push("clear".to_owned());
        Ok(AndroidRunnerFusedMockResult { active: false, reason: None })
    }
}

#[async_trait]
impl AndroidRunnerClipboardToolsConnection for FakeRunner {
    async fn read_clipboard(&self) -> TrailResult<String> {
        Ok(self.clipboard_text())
    }

    async fn write_clipboard(&self, text: String) -> TrailResult<usize> {
        let mut state = lock(&self.state);
        if let Some(error) = &state.clipboard_write_failure {
            return Err(error.clone());
        }
        let count = text.len();
        state.clipboard_text = text;
        Ok(count)
    }
}

// The mirror

/// A mirror whose control socket records what it is sent (scrcpy before the Runner).
#[derive(Default)]
pub(crate) struct ControlRecordingHub {
    sent: Arc<Mutex<Vec<Vec<u8>>>>,
}

impl ControlRecordingHub {
    pub(crate) fn new() -> Arc<Self> {
        Arc::default()
    }

    pub(crate) fn messages(&self) -> Vec<Vec<u8>> {
        lock(&self.sent).clone()
    }
}

#[async_trait]
impl AndroidScreenStreamHubbing for ControlRecordingHub {
    fn open_screen_stream(&self, _geometry: ScreenGeometry) -> TrailResult<Arc<dyn PlatformScreenStreamSubscription>> {
        Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "No stream in this test."))
    }

    fn open_visual_observation(
        &self,
        _geometry: ScreenGeometry,
    ) -> TrailResult<Box<dyn PlatformVisualObservationSubscription>> {
        Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "No visual observation in this test."))
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        SessionTeardownReport::clean()
    }

    async fn recover_absence(&self, _guest_serial: Option<String>) -> SessionTeardownReport {
        SessionTeardownReport::clean()
    }

    async fn control_target(&self, _geometry: AndroidGeometryResolver) -> TrailResult<AndroidStreamControlTarget> {
        let sent = self.sent.clone();
        Ok(AndroidStreamControlTarget {
            video_pixel_size: ScreenPixelSize::new(720, 1_600)?,
            channel: 1,
            send: Arc::new(move |messages| {
                lock(&sent).extend(messages.iter().map(|message| message.to_vec()));
                async { Ok(()) }.boxed()
            }),
        })
    }
}

// The Session connection

pub(crate) fn connection_parts(shell: &Arc<DeviceShell>) -> AndroidDeviceSessionConnectionParts {
    let token = GenerationToken {
        daemon_boot_id: "daemon".to_owned(),
        device_id: device_id(),
        boot_identity: "boot".to_owned(),
        ordinal: 1,
        session_id: "s".to_owned(),
    };
    let supervisor = AndroidRunnerProcessSupervisor::new(
        Arc::new(AndroidSubprocessRunnerProcessExecutor::new(shell.clone())),
        shell.clone(),
        ContinuousRuntimeClock::shared(),
    );
    let cleanup = Arc::new(AndroidRunnerSessionCleanup::new(
        "adb",
        SERIAL,
        token,
        Arc::new(supervisor),
        Arc::new(AndroidRunnerGenerationState::new("Android device")),
        Duration::from_secs(1),
    ));
    let mut parts = AndroidDeviceSessionConnectionParts::new(
        cleanup,
        "adb",
        SERIAL,
        shell.clone(),
        Arc::new(AndroidApplicationProvider::new("adb", SERIAL, Some(device_id()), shell.clone())),
        AndroidApplicationContextProvider::new(SERIAL, "adb", shell.clone(), 1),
        Duration::from_secs(1),
        device_id(),
        ContinuousRuntimeClock::shared(),
    );
    let socket = shell.clone();
    parts.socket_shell = Arc::new(move |_serial, command| {
        socket.record_socket(command);
        async { Ok(()) }.boxed()
    });
    parts.shell_runner = Arc::new(NoDeviceShell);
    parts
}

pub(crate) fn make_connection(shell: &Arc<DeviceShell>) -> Arc<AndroidDeviceSessionConnection> {
    AndroidDeviceSessionConnection::new(connection_parts(shell))
}

pub(crate) fn make_connection_with(
    shell: &Arc<DeviceShell>,
    change: impl FnOnce(&mut AndroidDeviceSessionConnectionParts),
) -> Arc<AndroidDeviceSessionConnection> {
    let mut parts = connection_parts(shell);
    change(&mut parts);
    AndroidDeviceSessionConnection::new(parts)
}

/// A connection with a flag that says whether the generation's route is gone.
pub(crate) fn make_connection_losing_route(
    shell: &Arc<DeviceShell>,
    lost: Arc<AtomicBool>,
) -> Arc<AndroidDeviceSessionConnection> {
    make_connection_with(shell, |parts| {
        parts.route_lost = Arc::new(move || {
            let lost = lost.load(Ordering::SeqCst);
            async move { lost }.boxed()
        });
    })
}

// Requests

pub(crate) fn point(x: f64, y: f64) -> NormalizedPoint {
    NormalizedPoint::new(x, y).expect("a point")
}

pub(crate) fn request(id: &str, action: PhysicalInputAction) -> PlatformInputActionRequest {
    PlatformInputActionRequest {
        action_id: id.to_owned(),
        action: PlatformInputAction::Physical(action),
        grounding: None,
        scrolls_past_screen_reader: false,
        deadline: None,
    }
}

pub(crate) fn tap() -> PlatformInputActionRequest {
    request("a1", PhysicalInputAction::Tap { point: point(0.5, 0.5) })
}

/// One interactive frame from `(id, phase, x, y)` per finger.
pub(crate) fn pointer_frame(
    gesture_id: &str,
    sequence: u64,
    fingers: &[(u8, InteractivePointerPhase, f64, f64)],
) -> InteractivePointerEvent {
    let contacts = fingers
        .iter()
        .map(|&(id, phase, x, y)| InteractivePointerContact::new(id, phase, point(x, y)).expect("a contact"))
        .collect();
    InteractivePointerEvent::new(gesture_id, sequence, contacts).expect("a frame")
}
