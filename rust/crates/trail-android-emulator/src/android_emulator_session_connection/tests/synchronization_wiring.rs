//! The Session connection wired into the Runtime: synchronization through an input and through an
//! explicit wait, the visual observation, a retired generation, and a teardown that fences a
//! capture whose caller left.

use std::future::Future;
use std::pin::pin;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use tokio::sync::{Notify, watch};
use trail_android::command::{AndroidCommand, CommandError, CommandResult, CommandRunner, CommandTermination};
use trail_android::{
    AndroidApplicationContextEventStream, AndroidApplicationContextEventStreamOpening,
    AndroidApplicationContextProvider, AndroidSynchronizationObservationGate,
};
use trail_android_runner::{
    AndroidRunnerGenerationState, AndroidRunnerOutputConnection, AndroidRunnerProcessSupervisor,
    AndroidRunnerRecoverableConnection, AndroidRunnerSessionCapabilityConnection, AndroidRunnerSessionCleanup,
    AndroidSubprocessRunnerProcessExecutor,
};
use trail_android_stream::{
    AndroidScreenStreamEventHandler, AndroidScreenStreamHub, AndroidScreenStreamSourceEvent,
    AndroidScreenStreamSourcing, AndroidScreenStreamTerminalHandler, AndroidScreenStreamVisualFrame,
};
use trail_base::testing::FakeRuntimeClock;
use trail_base::{
    Buffering, Capabilities, DeviceId, DeviceNamespace, RuntimeClock, SharedClock, TrailError, TrailErrorCode,
    TrailResult, throwing_event_stream,
};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceDiscoveryProvider, DeviceObservedState};
use trail_runtime::{
    CleanupFailure, DevicePhysicalOrientation, DeviceSessionConnection, GenerationToken, InputAction,
    InputActionRequest, InputCompletionPolicy, InputCompletionPolicyFields, InputConnection,
    PerceptionOutputConnection, PerceptionRequest, PerceptionRole, PerceptionSnapshot, PhysicalInputAction,
    PlatformActionResult, PlatformInputActionRequest, PlatformPerceptionNode, PlatformPerceptionObservation,
    ScreenGeometry, ScreenPixelSize, ScreenRect, SessionClientKind, SessionOwnerRequest, SessionReadiness,
    SessionSetupFailure, SessionTeardownReport, SynchronizationMode, SynchronizationSignal, SynchronizationTerminal,
    SynchronizationWaitRequest, visual_observation_limits,
};
use trail_session::{RuntimeCoordinator, RuntimeCoordinatorConfiguration, RuntimePolicy, SessionAdapter};

use crate::{AndroidEmulatorSessionConnection, AndroidEmulatorSessionConnectionParts};

const APPLICATION_ID: &str = "com.example.app";
const SERIAL: &str = "emulator-sync-wiring";
const POLL_NANOSECONDS: u64 = 10_000_000;

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

fn wiring_geometry() -> ScreenGeometry {
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, 100.0, 200.0).unwrap(),
        Some(ScreenPixelSize::new(200, 400).unwrap()),
        2.0,
        Some(DevicePhysicalOrientation::Portrait),
        None,
        None,
    )
    .unwrap()
}

fn policy(mode: SynchronizationMode) -> InputCompletionPolicy {
    let mut fields = InputCompletionPolicyFields::mode(mode);
    fields.signal = Some(SynchronizationSignal::Semantic);
    fields.application_id = Some(APPLICATION_ID.to_owned());
    fields.timeout_milliseconds = Some(1_000);
    fields.poll_interval_milliseconds = Some(10);
    fields.quiet_window_milliseconds = Some(20);
    InputCompletionPolicy::new(fields).unwrap()
}

fn contains_text(snapshot: &PerceptionSnapshot, expected: &str) -> bool {
    snapshot.elements.iter().any(|element| {
        [&element.label, &element.title, &element.value, &element.placeholder]
            .into_iter()
            .flatten()
            .any(|text| text.contains(expected))
    })
}

/// Runs `operation` to its end, moving the clock to each poll the synchronization parks on.
async fn polled<T>(clock: &FakeRuntimeClock, operation: impl Future<Output = T>) -> T {
    let mut operation = pin!(operation);
    loop {
        let next = clock.now() + POLL_NANOSECONDS;
        tokio::select! {
            biased;
            value = &mut operation => return value,
            () = clock.advance_to_sleep_until(next) => {}
        }
    }
}

#[tokio::test]
async fn synchronization_lifecycle() {
    let geometry = wiring_geometry();
    let device_id = DeviceId::new(DeviceNamespace::AndroidEmulator, "sync-wiring-emulator").unwrap();
    let mut init = DeviceDescriptorInit::new(
        device_id.clone(),
        "Synchronization Wiring Emulator",
        "Android API 36",
        DeviceObservedState::Started,
        1,
    );
    init.boot_identity = Some("sync-wiring-boot".to_owned());
    init.session_readiness = SessionReadiness::Ready;
    let device = DeviceDescriptor::new(init).unwrap();
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let raw = WiringRunnerConnection::new(geometry);
    let source = Arc::new(WiringScreenStreamSource::default());
    let adapter = Arc::new(WiringSessionAdapter {
        device: device.clone(),
        raw: raw.clone(),
        source: source.clone(),
        clock: clock.clone(),
    });
    let mut configuration = RuntimeCoordinatorConfiguration::new("android-sync-wiring-daemon", vec![adapter]);
    configuration.clock = clock.clone() as SharedClock;
    let runtime = RuntimeCoordinator::new(configuration).unwrap();
    let owner = SessionOwnerRequest::new(
        SessionClientKind::Test,
        "android-sync-wiring",
        "conformance.android-sync-wiring",
        "android-sync-wiring",
        None,
    )
    .unwrap();
    let handle = runtime.open_session(&device_id, &owner).await.unwrap();

    let request = InputActionRequest::new(
        "00000000-0000-4000-8000-000000000601",
        InputAction::Physical(PhysicalInputAction::Home),
        policy(SynchronizationMode::Settled),
        false,
        None,
        false,
    )
    .unwrap();
    let receipt = polled(&clock, handle.access().perform_input(request)).await.unwrap();
    let synchronization = receipt.synchronization.expect("a settled input reports its synchronization");
    assert!(synchronization.changed);
    assert_eq!(synchronization.terminal, SynchronizationTerminal::Settled);
    assert!(synchronization.terminal_snapshot.as_deref().is_some_and(|snapshot| contains_text(snapshot, "STATE=1")));

    let visual = handle.access().capture_visual_observation().await.unwrap();
    assert_eq!(visual.geometry, geometry);
    assert_eq!(visual.reference.sequence, 1);
    assert_eq!(source.start_count(), 1);

    let baseline = handle
        .access()
        .capture_perception_snapshot(Some(PerceptionRequest::new(APPLICATION_ID).unwrap()))
        .await
        .unwrap();
    raw.advance_after_next_perception();
    let wait = SynchronizationWaitRequest::new(
        Some(APPLICATION_ID.to_owned()),
        policy(SynchronizationMode::Change),
        Some(baseline.reference()),
        None,
        None,
    )
    .unwrap();
    let explicit = polled(&clock, handle.access().wait_for_synchronization(&wait)).await.unwrap();
    assert!(explicit.changed);
    assert_eq!(explicit.terminal, SynchronizationTerminal::Changed);
    assert!(explicit.terminal_snapshot.as_deref().is_some_and(|snapshot| contains_text(snapshot, "STATE=2")));

    runtime.invalidate_session(&device_id, TrailError::new(TrailErrorCode::SessionStale, "Test generation retired."));
    let stale = handle.access().ping().await.expect_err("the retired generation refuses access");
    assert_eq!(stale.code, TrailErrorCode::SessionStale);
    handle.close();
    let runtime_shutdown = runtime.shutdown().await;
    assert!(runtime_shutdown.cleanup_failures.is_empty());
    assert_eq!(raw.shutdown_count(), 1);
    assert_eq!(source.stop_count(), 1);

    let blocking_raw = WiringRunnerConnection::new(geometry);
    let blocking_source = Arc::new(WiringScreenStreamSource::default());
    let token = GenerationToken {
        daemon_boot_id: "android-sync-wiring-direct".into(),
        device_id: device_id.clone(),
        boot_identity: "sync-wiring-boot".into(),
        ordinal: 2,
        session_id: "android-sync-wiring-direct".into(),
    };
    let direct_gate = AndroidSynchronizationObservationGate::new();
    let direct = wiring_connection(
        blocking_raw.clone(),
        blocking_source.clone(),
        &token,
        1_000_000_000,
        direct_gate.clone(),
        clock.clone(),
    );
    blocking_raw.block_next_perception();
    let observation = tokio::spawn({
        let direct = direct.clone();
        async move { direct.capture_perception(&PerceptionRequest::new(APPLICATION_ID).unwrap()).await }
    });
    blocking_raw.wait_until_perception_is_blocked().await;
    observation.abort();
    let shutdown = tokio::spawn({
        let direct = direct.clone();
        async move { direct.shutdown().await }
    });
    while !direct.has_begun_shutdown_for_testing() {
        tokio::task::yield_now().await;
    }
    assert!(direct_gate.snapshot().is_invalidated);
    // The capture keeps its admission until the Runner returns, even with its caller gone: the
    // Runner is not torn down under it.
    for _ in 0..100 {
        tokio::task::yield_now().await;
    }
    assert!(!shutdown.is_finished());
    assert_eq!(blocking_raw.shutdown_count(), 0);
    blocking_raw.release_blocked_perception();
    let cancelled = observation.await.expect_err("the observation's caller left");
    assert!(cancelled.is_cancelled());
    let direct_shutdown = shutdown.await.unwrap();
    assert!(direct_shutdown.resource_absence_proven);
    assert_eq!(blocking_raw.shutdown_count(), 1);
    // This direct connection never opens the stream or the visual observation, so the source,
    // started lazily, never starts.
    assert_eq!(blocking_source.stop_count(), 0);
}

fn wiring_connection(
    raw: Arc<WiringRunnerConnection>,
    source: Arc<WiringScreenStreamSource>,
    token: &GenerationToken,
    screenshot_deadline_nanoseconds: u64,
    synchronization_gate: AndroidSynchronizationObservationGate,
    clock: Arc<FakeRuntimeClock>,
) -> Arc<AndroidEmulatorSessionConnection> {
    let runner = Arc::new(WiringADBExecutor);
    let hub = AndroidScreenStreamHub::new(source, clock.clone());
    let supervisor = AndroidRunnerProcessSupervisor::new(
        Arc::new(AndroidSubprocessRunnerProcessExecutor::new(runner.clone())),
        runner.clone(),
        clock.clone(),
    );
    let cleanup = Arc::new(AndroidRunnerSessionCleanup::new(
        "adb",
        SERIAL,
        token.clone(),
        Arc::new(supervisor),
        Arc::new(AndroidRunnerGenerationState::new("Android Emulator")),
        Duration::from_secs(1),
    ));
    let attached_connection = cleanup.attach_connection(raw.clone());
    let attached_hub = cleanup.attach_stream_hub(hub.clone());
    assert!(attached_connection && attached_hub, "the wiring cleanup owns its connection and hub alone");
    let mut parts = AndroidEmulatorSessionConnectionParts::new(
        Some(raw),
        cleanup,
        "adb",
        SERIAL,
        screenshot_deadline_nanoseconds,
        runner.clone(),
        clock.clone(),
    );
    parts.stream_hub = Some(hub);
    parts.synchronization_gate = synchronization_gate;
    parts.application_context_provider = AndroidApplicationContextProvider::with_sources(
        SERIAL,
        "adb",
        runner,
        Arc::new(WiringApplicationContextEventStreamOpener),
        clock,
        token.ordinal,
    );
    AndroidEmulatorSessionConnection::new(parts)
}

struct WiringSessionAdapter {
    device: DeviceDescriptor,
    raw: Arc<WiringRunnerConnection>,
    source: Arc<WiringScreenStreamSource>,
    clock: Arc<FakeRuntimeClock>,
}

impl Capabilities for WiringSessionAdapter {}

#[async_trait]
impl DeviceDiscoveryProvider for WiringSessionAdapter {
    fn adapter_id(&self) -> String {
        "android-sync-wiring-adapter".to_owned()
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        Ok(vec![self.device.clone()])
    }
}

#[async_trait]
impl SessionAdapter for WiringSessionAdapter {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::AndroidEmulator
    }

    async fn resolve_device(&self, device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        if *device_id != self.device.device_id {
            return Err(TrailError::new(TrailErrorCode::DeviceNotFound, "Unknown wiring test device."));
        }
        Ok(self.device.clone())
    }

    async fn create_session(
        &self,
        device: &DeviceDescriptor,
        token: &GenerationToken,
        policy: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        if device.device_id != self.device.device_id {
            return Err(SessionSetupFailure {
                error: TrailError::new(TrailErrorCode::DeviceNotFound, "Unknown wiring test device."),
                resource_absence_proven: true,
            });
        }
        Ok(wiring_connection(
            self.raw.clone(),
            self.source.clone(),
            token,
            policy.connection_deadline_nanoseconds,
            AndroidSynchronizationObservationGate::new(),
            self.clock.clone(),
        ))
    }

    async fn recover_session_absence(&self, _device_id: &DeviceId) -> SessionTeardownReport {
        SessionTeardownReport::clean()
    }

    async fn shutdown_adapter(&self) -> Vec<CleanupFailure> {
        Vec::new()
    }
}

#[derive(Default)]
struct RunnerState {
    semantic_state: u64,
    advance_after_perception: bool,
    block_next_perception: bool,
    shutdown_count: usize,
}

/// A Runner whose screen says `STATE=<n>`: each input moves it on, and a capture can be told to
/// move it on after it reads, or to hold until released.
struct WiringRunnerConnection {
    geometry: ScreenGeometry,
    state: Mutex<RunnerState>,
    blocked: watch::Sender<bool>,
    release: Notify,
}

impl WiringRunnerConnection {
    fn new(geometry: ScreenGeometry) -> Arc<Self> {
        Arc::new(Self { geometry, state: Mutex::default(), blocked: watch::Sender::new(false), release: Notify::new() })
    }

    fn advance_after_next_perception(&self) {
        locked(&self.state).advance_after_perception = true;
    }

    fn block_next_perception(&self) {
        locked(&self.state).block_next_perception = true;
    }

    async fn wait_until_perception_is_blocked(&self) {
        let mut blocked = self.blocked.subscribe();
        blocked.wait_for(|blocked| *blocked).await.expect("the sender lives with the connection");
    }

    fn release_blocked_perception(&self) {
        self.release.notify_one();
    }

    fn shutdown_count(&self) -> usize {
        locked(&self.state).shutdown_count
    }
}

impl Capabilities for WiringRunnerConnection {}

#[async_trait]
impl DeviceSessionConnection for WiringRunnerConnection {
    async fn ping(&self) -> TrailResult<()> {
        Ok(())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        locked(&self.state).shutdown_count += 1;
        SessionTeardownReport::clean()
    }
}

#[async_trait]
impl AndroidRunnerRecoverableConnection for WiringRunnerConnection {
    async fn recover_absence(&self) -> SessionTeardownReport {
        SessionTeardownReport::clean()
    }
}

#[async_trait]
impl AndroidRunnerOutputConnection for WiringRunnerConnection {
    async fn screen_geometry(&self) -> TrailResult<ScreenGeometry> {
        Ok(self.geometry)
    }

    async fn capture_perception(&self, request: PerceptionRequest) -> TrailResult<PlatformPerceptionObservation> {
        let block = std::mem::take(&mut locked(&self.state).block_next_perception);
        if block {
            self.blocked.send_replace(true);
            self.release.notified().await;
            self.blocked.send_replace(false);
        }
        let state = {
            let mut state = locked(&self.state);
            let current = state.semantic_state;
            if std::mem::take(&mut state.advance_after_perception) {
                state.semantic_state += 1;
            }
            current
        };
        let mut root = PlatformPerceptionNode::new(
            0,
            None,
            PerceptionRole::Application,
            "android.view.View",
            self.geometry.viewport_in_screen_points,
            true,
        );
        root.accessibility_identifier = Some("sync.wiring.root".to_owned());
        root.label = Some(format!("STATE={state}"));
        Ok(PlatformPerceptionObservation::new(request.application_id, self.geometry, vec![root]))
    }
}

#[async_trait]
impl InputConnection for WiringRunnerConnection {
    async fn perform_input(&self, _request: PlatformInputActionRequest) -> TrailResult<PlatformActionResult> {
        locked(&self.state).semantic_state += 1;
        Ok(PlatformActionResult {
            resolution: None,
            resolution_nanoseconds: 1,
            dispatch_nanoseconds: 1,
            touches: Vec::new(),
        })
    }
}

impl AndroidRunnerSessionCapabilityConnection for WiringRunnerConnection {}

#[derive(Default)]
struct SourceState {
    geometry: Option<ScreenGeometry>,
    on_event: Option<AndroidScreenStreamEventHandler>,
    starts: usize,
    stops: usize,
    sequence: u64,
}

/// A frame source that answers each visual sample request with a flat luma sample at once.
#[derive(Default)]
struct WiringScreenStreamSource {
    state: Mutex<SourceState>,
}

impl WiringScreenStreamSource {
    fn start_count(&self) -> usize {
        locked(&self.state).starts
    }

    fn stop_count(&self) -> usize {
        locked(&self.state).stops
    }
}

#[async_trait]
impl AndroidScreenStreamSourcing for WiringScreenStreamSource {
    fn start(
        &self,
        declared_geometry: ScreenGeometry,
        on_event: AndroidScreenStreamEventHandler,
        _on_terminal: AndroidScreenStreamTerminalHandler,
    ) -> TrailResult<()> {
        let mut state = locked(&self.state);
        state.geometry = Some(declared_geometry);
        state.on_event = Some(on_event);
        state.starts += 1;
        Ok(())
    }

    fn request_keyframe(&self) {}

    fn request_visual_sample(&self) {
        let emission = {
            let mut state = locked(&self.state);
            let (Some(geometry), Some(callback)) = (state.geometry, state.on_event.clone()) else { return };
            state.sequence += 1;
            (geometry, state.sequence, callback)
        };
        let (geometry, sequence, callback) = emission;
        callback(AndroidScreenStreamSourceEvent::Visual(AndroidScreenStreamVisualFrame {
            captured_at_monotonic_nanoseconds: sequence,
            geometry,
            luma: vec![sequence as u8; visual_observation_limits::SAMPLE_BYTE_COUNT],
        }));
    }

    async fn stop(&self) -> SessionTeardownReport {
        let mut state = locked(&self.state);
        state.stops += 1;
        state.on_event = None;
        state.geometry = None;
        SessionTeardownReport::clean()
    }

    async fn recover_absence(&self, _guest_serial: Option<String>) -> SessionTeardownReport {
        let mut state = locked(&self.state);
        state.on_event = None;
        state.geometry = None;
        SessionTeardownReport::clean()
    }
}

/// adb for a guest with the app in front: the reconcile read finds it resumed and running, and
/// every other command succeeds silently (`pidof` finds no Runner).
struct WiringADBExecutor;

impl CommandRunner for WiringADBExecutor {
    async fn run(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        let has = |argument: &str| command.arguments.iter().any(|candidate| candidate == argument);
        let output = if has(&AndroidApplicationContextProvider::reconcile_script()) {
            format!(
                "topResumedActivity=ActivityRecord{{11aa u0 {APPLICATION_ID}/.MainActivity}} t2}}\n\
                 --trail-process-list--\n\
                 {APPLICATION_ID}"
            )
        } else if has("resolve-activity") {
            "com.example.launcher/.Launcher".to_owned()
        } else if has("get-current-user") {
            "0".to_owned()
        } else {
            String::new()
        };
        Ok(CommandResult {
            termination: CommandTermination::Exited(if has("pidof") { 1 } else { 0 }),
            standard_output: output,
            standard_error: String::new(),
        })
    }
}

/// An application event stream that never reports anything; cancelling it ends it.
struct WiringApplicationContextEventStreamOpener;

impl AndroidApplicationContextEventStreamOpening for WiringApplicationContextEventStreamOpener {
    fn open(&self, _command: AndroidCommand) -> AndroidApplicationContextEventStream {
        let (sender, lines) = throwing_event_stream::<String, TrailError>(Buffering::Newest(1));
        AndroidApplicationContextEventStream::new(lines, move || sender.finish())
    }
}
