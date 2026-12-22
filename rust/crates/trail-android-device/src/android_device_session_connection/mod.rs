//! The Runtime connection of one physical Android device Session generation.

mod applications;
mod input;
mod keys;
mod mock_location;
mod restore;
mod tools;

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;

use async_trait::async_trait;
use futures_util::future::{BoxFuture, FutureExt, Shared};
use tokio::sync::Notify;
use trail_android::adb::{AdbServerClient, AdbServerError, DEFAULT_TIMEOUT};
use trail_android::command::{AndroidCommand, CommandRunner, SharedCommandRunner};
use trail_android::log::{DEVICE, RUNNER as LOG};
use trail_android::{
    AndroidApplicationContextProvider, AndroidApplicationProvider, AndroidDisplayGeometryReader,
    AndroidScreenshotCapturer, AndroidSubprocessScreenshotCommandExecutor, AndroidSynchronizationObservationGate,
    AndroidSynchronizationVisualSubscription, AndroidTalkBackObservation, AndroidTalkBackRestoreFiles, command_failure,
    display_read_error, is_command_failure, protected_screen_reader,
};
use trail_android_runner::{
    AndroidRunnerPush, AndroidRunnerPushConnection, AndroidRunnerSessionCapabilityConnection,
    AndroidRunnerSessionCleanup,
};
use trail_android_stream::{
    AndroidScrcpyArtifactProvider, AndroidScrcpyAudioSource, AndroidScrcpyAudioSourceDependencies,
    AndroidScrcpyUhidChannels, AndroidScreenStreamHubbing, AndroidScreenVideoRecording, adb_process_factory,
    adb_tunnel_factory,
};
use trail_base::{
    Buffering, Capabilities, CapabilityRequest, ChangeSignal, DeviceId, EventSender, EventStream, OwnedTask,
    SharedClock, TrailError, TrailErrorCode, TrailResult, capability_of, event_stream,
};
use trail_device::{
    DeviceDisconnection, DeviceLockChangeObserving, DeviceLockConnection, DeviceLockErrors, DeviceLockState,
    DeviceOrientationConnection, DeviceRotationLock, DeviceRotationLockChangeObserving, DeviceRotationLockConnection,
    ProtectedScreen, ProtectedScreenConnection, ScreenContentChangeObserving, ScreenGeometryChangeObserving,
};
use trail_logging::LogValue;
use trail_runtime::{
    CleanupFailure, DevicePhysicalOrientation, DeviceSessionConnection, HardwareButton, PerceptionOutputConnection,
    PerceptionRequest, PlatformPerceptionObservation, PlatformScreenVideoRecording, PlatformScreenshot,
    PlatformVisualObservationSubscription, ScreenGeometry, ScreenOutputConnection, ScreenVideoConnection,
    ScreenVideoRequest, ScreenVideoSoundUnavailableReason, SessionConnectionContext, SessionContextBindingConnection,
    SessionTeardownReport, VisualOutputConnection,
};
use trail_screen_recording::{ScreenVideoDetach, ScreenVideoSoundFiles, UnavailableScreenVideoSoundFiles};
use trail_stream::{PlatformScreenStreamSubscription, ScreenStreamOutputConnection};

pub use mock_location::AndroidMockLocationConnection;

use crate::android_interface_rotation::AndroidInterfaceRotation;
use crate::{AndroidDeviceShellRunning, AndroidKeyguardObservation};
use input::PointerGesture;
use mock_location::ActiveMockLocation;

/// Where a physical device's Session has its Runner. Android does not start the Runner (not
/// direct-boot aware) before the user's first unlock after a boot: the Session then comes up
/// `Locked`, turns `Unlocking` when the unlock is seen, and `Ready` once the Runner answers. A
/// Runner that cannot start after the unlock leaves the Session `Failed`; its ping then fails and
/// the Runtime retires it.
#[derive(Clone)]
pub(crate) enum AndroidDeviceRunnerPhase {
    Locked,
    Unlocking,
    Ready(Arc<dyn AndroidRunnerSessionCapabilityConnection>),
    Failed(TrailError),
}

/// Runs one shell command (serial, command) through the adb server's socket: what the lock screen
/// keys use, so the user's PIN never sits in a host process's arguments.
pub type AndroidSocketShell =
    Arc<dyn Fn(String, String) -> BoxFuture<'static, Result<(), AdbServerError>> + Send + Sync>;

/// True when the generation's adb route is gone (the adapter's presence decides; it may wait a
/// moment for adb's push, which can come after the Runner's socket closed).
pub type AndroidRouteLossCheck = Arc<dyn Fn() -> BoxFuture<'static, bool> + Send + Sync>;

/// What a Session connection is made of. [`AndroidDeviceSessionConnectionParts::new`] fills what a
/// test does not replace.
pub struct AndroidDeviceSessionConnectionParts {
    pub connection: Option<Arc<dyn AndroidRunnerSessionCapabilityConnection>>,
    pub cleanup: Arc<AndroidRunnerSessionCleanup>,
    /// Where the rotation the user had is kept, and which adb transport it is read through; `None`
    /// refuses to turn the device.
    pub rotation: Option<AndroidRotationJournal>,
    pub adb_path: PathBuf,
    pub serial: String,
    pub boot_identity: String,
    pub command_runner: SharedCommandRunner,
    pub application_provider: Arc<AndroidApplicationProvider>,
    pub application_context_provider: AndroidApplicationContextProvider,
    pub operation_timeout: Duration,
    pub device_id: DeviceId,
    pub route_lost: AndroidRouteLossCheck,
    pub stream_hub: Option<Arc<dyn AndroidScreenStreamHubbing>>,
    /// The pinned scrcpy server, for the sound of a recording.
    pub scrcpy_artifact_provider: Option<AndroidScrcpyArtifactProvider>,
    /// Writes the sound of a recording.
    pub sounds: Arc<dyn ScreenVideoSoundFiles>,
    pub screenshot_capturer: Arc<AndroidScreenshotCapturer>,
    pub socket_shell: AndroidSocketShell,
    pub shell_runner: Arc<dyn AndroidDeviceShellRunning>,
    pub clock: SharedClock,
}

/// The restoration journal of the device's rotation, tied to one adb transport.
#[derive(Debug, Clone)]
pub struct AndroidRotationJournal {
    pub file: PathBuf,
    pub transport_id: String,
}

impl AndroidDeviceSessionConnectionParts {
    #[allow(clippy::too_many_arguments, reason = "what no Session can do without")]
    pub fn new(
        cleanup: Arc<AndroidRunnerSessionCleanup>,
        adb_path: impl Into<PathBuf>,
        serial: impl Into<String>,
        command_runner: SharedCommandRunner,
        application_provider: Arc<AndroidApplicationProvider>,
        application_context_provider: AndroidApplicationContextProvider,
        operation_timeout: Duration,
        device_id: DeviceId,
        clock: SharedClock,
    ) -> Self {
        Self {
            connection: None,
            cleanup,
            rotation: None,
            adb_path: adb_path.into(),
            serial: serial.into(),
            boot_identity: String::new(),
            command_runner,
            application_provider,
            application_context_provider,
            operation_timeout,
            device_id,
            route_lost: Arc::new(|| async { false }.boxed()),
            stream_hub: None,
            scrcpy_artifact_provider: None,
            sounds: Arc::new(UnavailableScreenVideoSoundFiles),
            screenshot_capturer: Arc::new(AndroidScreenshotCapturer::guest(Arc::new(
                AndroidSubprocessScreenshotCommandExecutor,
            ))),
            socket_shell: Arc::new(|serial, command| {
                async move {
                    AdbServerClient::default().shell_with(&serial, &command, 4 * 1_024, DEFAULT_TIMEOUT).await.map(drop)
                }
                .boxed()
            }),
            shell_runner: Arc::new(AdbServerClient::default()),
            clock,
        }
    }
}

struct State {
    runner_phase: AndroidDeviceRunnerPhase,
    /// Signals opened before the Runner is ready (locked after boot) that end once it is ready, so
    /// their observer opens them again with the Runner's pushes.
    runner_ready_waiters: Vec<EventSender<()>>,
    keyguard: Option<AndroidKeyguardObservation>,
    talkback_restore: Option<(DeviceId, AndroidTalkBackRestoreFiles)>,
    /// Set while this Session simulates the location: the feeder that keeps the fix fresh and what
    /// the device had before.
    mock_location: Option<ActiveMockLocation>,
    /// What `mock_location_original` read before the first simulation, kept for
    /// `simulate_location`.
    mock_location_read: Option<crate::AndroidMockLocationRestore>,
    talkback_observation: Option<(AndroidTalkBackObservation, u64)>,
    /// True while the Runner's settings push is actively invalidating `talkback_observation` on
    /// every accessibility setting change, avoiding redundant 400 ms `adb shell` reads.
    talkback_settings_watch_active: bool,
    /// TalkBack `versionName` per package, read once per Session (it picks the keymap).
    talkback_versions: HashMap<String, String>,
    /// Replaced by a fresh signal to end every stream opened on it.
    lock_changes: ChangeSignal<()>,
    keyguard_watcher: Option<OwnedTask<()>>,
    rotation_changes: ChangeSignal<()>,
    rotation_watcher: Option<OwnedTask<()>>,
    /// Hardware buttons currently held through live down/up edges, with their press time.
    held_buttons: HashMap<HardwareButton, u64>,
    /// Admission: an operation in flight is part of the Session's lifetime, so teardown waits for
    /// it before the Runner goes away.
    is_closing: bool,
    /// The live pointer gesture in flight: where it runs and the fingers still down (as of the last
    /// frame). The Runner takes one finger; a gesture on it that gains a second one moves to scrcpy.
    pointer_gesture: Option<PointerGesture>,
    active_operation_count: usize,
    shutdown: Option<Shared<BoxFuture<'static, SessionTeardownReport>>>,
}

impl State {
    fn set_runner_phase(&mut self, phase: AndroidDeviceRunnerPhase) {
        self.runner_phase = phase;
        if matches!(self.runner_phase, AndroidDeviceRunnerPhase::Ready(_)) {
            for waiter in self.runner_ready_waiters.drain(..) {
                waiter.send(());
                waiter.finish();
            }
        }
    }

    fn lock_state(&self) -> DeviceLockState {
        let keyguard = self.keyguard.as_ref().map(AndroidKeyguardObservation::lock_state);
        match &self.runner_phase {
            AndroidDeviceRunnerPhase::Locked => DeviceLockState::Locked,
            AndroidDeviceRunnerPhase::Unlocking => DeviceLockState::Unlocking,
            AndroidDeviceRunnerPhase::Ready(_) => keyguard.unwrap_or(DeviceLockState::Unlocked),
            // Nothing reads the lock without the Runner: the last keyguard read, else locked.
            AndroidDeviceRunnerPhase::Failed(_) => keyguard.unwrap_or(DeviceLockState::Locked),
        }
    }
}

/// The Session connection of a physical Android device: everything rides the warm Runner, which
/// works over adb on any device with USB debugging, and adb shell reads.
///
/// The lock screen is the device's own (`AndroidKeyguardObservation`): unlike the emulator,
/// credential storage stays open after the first unlock, so the keyguard is read on the Runner's
/// screen change push, never on a timer. While it is up the Session reports `Locked`, the
/// application context reports the system window instead of the app underneath, and what needs the
/// app (its tree, element input, launching) fails `device_locked`. Physical touch and typing still
/// go through, so the user's PIN can be entered; Trail never unlocks on its own.
///
/// The mirror is the pinned scrcpy server, started on the first viewer or the first input before
/// the Runner; screenshots are the guest's `screencap`. Both capture `FLAG_SECURE` windows (the
/// PIN/pattern bouncer) black, so the Session says `capture_shows_protected_screens == false` and
/// the clients show the protected screen card. Before the Runner (the first unlock after a boot)
/// the screen stays usable: geometry is read over adb, touches go through scrcpy's control socket
/// and keys through adb.
///
/// Screen video is the mirror's own H.264 written into MP4. It has no sound: encoding it takes a
/// platform encoder this daemon does not have, and the video says it is unavailable.
pub struct AndroidDeviceSessionConnection {
    this: Weak<Self>,
    cleanup: Arc<AndroidRunnerSessionCleanup>,
    rotation: Option<AndroidInterfaceRotation>,
    adb_path: PathBuf,
    serial: String,
    /// What the Session shows this generation: the person's confirmation for erasing app data.
    /// `None` until the Runtime binds it; an erase then refuses.
    session_context: Mutex<Option<SessionConnectionContext>>,
    boot_identity: String,
    command_runner: SharedCommandRunner,
    application_provider: Arc<AndroidApplicationProvider>,
    application_context_provider: AndroidApplicationContextProvider,
    synchronization_gate: AndroidSynchronizationObservationGate,
    operation_timeout: Duration,
    socket_shell: AndroidSocketShell,
    clock: SharedClock,
    device_id: DeviceId,
    route_lost: AndroidRouteLossCheck,
    stream_hub: Option<Arc<dyn AndroidScreenStreamHubbing>>,
    scrcpy_artifact_provider: Option<AndroidScrcpyArtifactProvider>,
    sounds: Arc<dyn ScreenVideoSoundFiles>,
    screenshot_capturer: Arc<AndroidScreenshotCapturer>,
    /// Runs the mock location scripts and the accessibility restore.
    shell_runner: Arc<dyn AndroidDeviceShellRunning>,
    /// Trail's UHID keyboard for the reader's shortcuts, plugged once per scrcpy control connection.
    scrcpy_keyboards: AndroidScrcpyUhidChannels,
    /// Trail's UHID touch screen for the touches TalkBack reads, plugged the same way.
    scrcpy_touch_screens: AndroidScrcpyUhidChannels,
    state: Mutex<State>,
    /// Woken when the last admitted operation finishes.
    operations_drained: Notify,
}

/// One admitted operation: part of the Session's lifetime until it is dropped. It moves into work
/// that runs on after its caller is gone (a capture the Runner has started).
struct Admission(Weak<AndroidDeviceSessionConnection>);

impl Drop for Admission {
    fn drop(&mut self) {
        // A connection already gone has no teardown left waiting.
        if let Some(connection) = self.0.upgrade() {
            connection.finish_operation();
        }
    }
}

fn private(value: impl std::fmt::Display) -> LogValue {
    LogValue::private(value)
}

impl AndroidDeviceSessionConnection {
    /// One keyguard read (three dumpsys filtered on the device).
    const KEYGUARD_READ_TIMEOUT: Duration = Duration::from_secs(5);
    /// The Runner pushes screen changes all through a scroll or an animation; the keyguard is read
    /// at most this often (pushes in between collapse into the next read).
    const KEYGUARD_READ_SPACING_NANOSECONDS: u64 = 300_000_000;
    const SCREEN_READER_STATE_LIFETIME_NANOSECONDS: u64 = 1_000_000_000;

    pub fn new(parts: AndroidDeviceSessionConnectionParts) -> Arc<Self> {
        let runner_phase = parts.connection.map_or(AndroidDeviceRunnerPhase::Locked, AndroidDeviceRunnerPhase::Ready);
        let rotation = parts.rotation.map(|rotation| AndroidInterfaceRotation {
            journal: rotation.file,
            adb_path: parts.adb_path.clone(),
            transport_id: rotation.transport_id,
            executor: parts.command_runner.clone(),
        });
        Arc::new_cyclic(|this| Self {
            this: this.clone(),
            cleanup: parts.cleanup,
            rotation,
            adb_path: parts.adb_path,
            serial: parts.serial,
            session_context: Mutex::default(),
            boot_identity: parts.boot_identity,
            command_runner: parts.command_runner,
            application_provider: parts.application_provider,
            application_context_provider: parts.application_context_provider,
            synchronization_gate: AndroidSynchronizationObservationGate::new(),
            operation_timeout: parts.operation_timeout,
            socket_shell: parts.socket_shell,
            clock: parts.clock,
            device_id: parts.device_id,
            route_lost: parts.route_lost,
            stream_hub: parts.stream_hub,
            scrcpy_artifact_provider: parts.scrcpy_artifact_provider,
            sounds: parts.sounds,
            screenshot_capturer: parts.screenshot_capturer,
            shell_runner: parts.shell_runner,
            scrcpy_keyboards: AndroidScrcpyUhidChannels::new(),
            scrcpy_touch_screens: AndroidScrcpyUhidChannels::new(),
            state: Mutex::new(State {
                runner_phase,
                runner_ready_waiters: Vec::new(),
                keyguard: None,
                talkback_restore: None,
                mock_location: None,
                mock_location_read: None,
                talkback_observation: None,
                talkback_settings_watch_active: false,
                talkback_versions: HashMap::new(),
                lock_changes: ChangeSignal::new(),
                keyguard_watcher: None,
                rotation_changes: ChangeSignal::new(),
                rotation_watcher: None,
                held_buttons: HashMap::new(),
                is_closing: false,
                pointer_gesture: None,
                active_operation_count: 0,
                shutdown: None,
            }),
            operations_drained: Notify::new(),
        })
    }

    fn state(&self) -> MutexGuard<'_, State> {
        // Every critical section leaves the state whole, so a panic elsewhere cannot corrupt it.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn runner_phase(&self) -> AndroidDeviceRunnerPhase {
        self.state().runner_phase.clone()
    }

    fn lock_state(&self) -> DeviceLockState {
        self.state().lock_state()
    }

    // Lifecycle

    async fn ping_runner_or_host(&self) -> TrailResult<()> {
        self.admitted(async {
            match self.runner_phase() {
                AndroidDeviceRunnerPhase::Ready(connection) => connection.ping().await,
                AndroidDeviceRunnerPhase::Locked | AndroidDeviceRunnerPhase::Unlocking => self.ping_host().await,
                AndroidDeviceRunnerPhase::Failed(error) => Err(error),
            }
        })
        .await
    }

    async fn confirm_runner_lease_readiness(&self) -> TrailResult<()> {
        self.admitted(async {
            match self.runner_phase() {
                AndroidDeviceRunnerPhase::Ready(connection) => connection.ping().await,
                AndroidDeviceRunnerPhase::Locked | AndroidDeviceRunnerPhase::Unlocking => Ok(()),
                AndroidDeviceRunnerPhase::Failed(error) => Err(error),
            }
        })
        .await
    }

    /// The device was unlocked after its boot and the Runner is starting.
    pub fn begin_unlocking(&self) {
        {
            let mut state = self.state();
            if state.is_closing || !matches!(state.runner_phase, AndroidDeviceRunnerPhase::Locked) {
                return;
            }
            state.set_runner_phase(AndroidDeviceRunnerPhase::Unlocking);
        }
        self.notify_lock_changes();
    }

    /// The Runner answered: from here on the lock state is the keyguard's.
    pub async fn activate_runner(&self, connection: Arc<dyn AndroidRunnerSessionCapabilityConnection>) {
        let refused = {
            let mut state = self.state();
            if state.is_closing {
                Some("android_device_runner_activation_after_close")
            } else if matches!(
                state.runner_phase,
                AndroidDeviceRunnerPhase::Locked | AndroidDeviceRunnerPhase::Unlocking
            ) {
                state.set_runner_phase(AndroidDeviceRunnerPhase::Ready(connection.clone()));
                None
            } else {
                Some("android_device_runner_activation_ignored")
            }
        };
        if let Some(event) = refused {
            LOG.debug(event, &[("serial", private(&self.serial))]);
            return;
        }
        self.start_keyguard_watch(&connection).await;
        self.start_rotation_watch(&connection);
        // The phase changed: subscribers read again, whatever the first keyguard read said.
        self.notify_lock_changes();
    }

    /// The Runner could not start after the unlock: the Session fails its next ping.
    pub fn fail_runner(&self, error: TrailError) {
        {
            let mut state = self.state();
            if state.is_closing
                || !matches!(state.runner_phase, AndroidDeviceRunnerPhase::Locked | AndroidDeviceRunnerPhase::Unlocking)
            {
                return;
            }
            state.set_runner_phase(AndroidDeviceRunnerPhase::Failed(error));
        }
        self.notify_lock_changes();
    }

    async fn shut_down(&self) -> SessionTeardownReport {
        let (task, ended) = {
            let mut state = self.state();
            if let Some(task) = &state.shutdown {
                (task.clone(), None)
            } else {
                let Some(this) = self.this.upgrade() else {
                    return SessionTeardownReport::new(false, Vec::new());
                };
                state.is_closing = true;
                state.held_buttons.clear();
                state.talkback_settings_watch_active = false;
                self.synchronization_gate.close();
                let ended = (
                    std::mem::take(&mut state.runner_ready_waiters),
                    state.keyguard_watcher.take(),
                    state.rotation_watcher.take(),
                    std::mem::take(&mut state.rotation_changes),
                    std::mem::take(&mut state.lock_changes),
                );
                let task = tokio::spawn(async move { this.tear_down().await })
                    .map(|joined| {
                        joined.unwrap_or_else(|error| {
                            LOG.debug("android_device_session_shutdown_task_failed", &[("cause", private(error))]);
                            SessionTeardownReport::new(false, Vec::new())
                        })
                    })
                    .boxed()
                    .shared();
                state.shutdown = Some(task.clone());
                (task, Some(ended))
            }
        };
        if let Some((waiters, keyguard_watcher, rotation_watcher, rotation_changes, lock_changes)) = ended {
            // The Session's lock is no longer the device's to say (unplugged, retired): observers
            // read once more, through whatever the device is now, before the signal ends.
            lock_changes.notify_all();
            for waiter in &waiters {
                waiter.finish();
            }
            // Dropping a watcher cancels it; dropping a signal ends its streams.
            drop((keyguard_watcher, rotation_watcher, rotation_changes, lock_changes));
        }
        task.await
    }

    async fn tear_down(&self) -> SessionTeardownReport {
        self.application_context_provider.stop().await;
        self.wait_for_operations_to_drain().await;
        self.lift_pointer_gesture().await;
        // The feeder is a host task: it ends with the Session. The device is put back by the restore
        // ledger, not here.
        self.stop_mock_location_feeder().await;
        // The Metro `adb reverse` rules Trail made for this Session go with it.
        self.application_provider.release_dev_server_reverses().await;
        let rotation = match &self.rotation {
            Some(rotation) => rotation.restore().await,
            None => Ok(()),
        };
        let mut report = self.cleanup.run().await;
        if let Err(error) = rotation {
            LOG.debug("android_rotation_restore_pending", &[("error", LogValue::error(&error))]);
            report.failures.push(CleanupFailure::new(
                "android-interface-rotation",
                TrailErrorCode::HostTransportUnavailable,
                "Android rotation restoration is pending until the next Session.",
            ));
        }
        report
    }

    // Rotation

    async fn turn_device(&self, orientation: DevicePhysicalOrientation) -> TrailResult<()> {
        self.admitted_unlocked("setDeviceOrientation", async { self.rotation()?.set(orientation).await }).await?;
        // A turn locks the rotation: its observers read at once, without waiting for the Runner's
        // settings push (a device already locked at that turn sends none).
        self.notify_rotation_changes();
        Ok(())
    }

    fn rotation(&self) -> TrailResult<&AndroidInterfaceRotation> {
        self.rotation.as_ref().ok_or_else(|| {
            TrailError::new(TrailErrorCode::CapabilityUnavailable, "Android rotation requires a restoration journal.")
        })
    }

    /// Forwards the Runner's settings push to the rotation subscribers and invalidates the cached
    /// TalkBack state whenever a watched accessibility setting changes. A Runner without the push
    /// leaves rotation on this Session's own changes and TalkBack on its short lifetime.
    fn start_rotation_watch(&self, connection: &Arc<dyn AndroidRunnerSessionCapabilityConnection>) {
        let previous = {
            let mut state = self.state();
            state.talkback_settings_watch_active = false;
            state.rotation_watcher.take()
        };
        drop(previous);
        let Some(changing) = capability_of::<dyn AndroidRunnerPushConnection, _>(connection) else {
            LOG.debug("android_device_rotation_watch_unavailable", &[("serial", private(&self.serial))]);
            return;
        };
        let this = self.this.clone();
        let watcher = OwnedTask::spawn(async move {
            match changing.pushes(AndroidRunnerPush::SettingsChanged).await {
                Ok(mut changes) => {
                    if let Some(connection) = this.upgrade() {
                        connection.set_talkback_settings_watch_active(true);
                    }
                    while changes.next().await.is_some() {
                        let Some(connection) = this.upgrade() else { return };
                        connection.forget_talkback_observation();
                        connection.notify_rotation_changes();
                    }
                }
                Err(error) => {
                    LOG.debug("android_device_rotation_watch_ended", &[("error", LogValue::error(&error))]);
                }
            }
            // The push ended with the Runner's channel: observers open the signal again.
            if let Some(connection) = this.upgrade() {
                connection.set_talkback_settings_watch_active(false);
                let ended = std::mem::take(&mut connection.state().rotation_changes);
                drop(ended);
            }
        });
        self.keep_watcher(watcher, |state| &mut state.rotation_watcher);
    }

    fn set_talkback_settings_watch_active(&self, active: bool) {
        let mut state = self.state();
        state.talkback_settings_watch_active = active && !state.is_closing;
    }

    /// Keeps a watcher for the Session's life; one that started while the Session closed is
    /// cancelled at once.
    fn keep_watcher(&self, watcher: OwnedTask<()>, slot: impl FnOnce(&mut State) -> &mut Option<OwnedTask<()>>) {
        let mut state = self.state();
        let refused = if state.is_closing { Some(watcher) } else { slot(&mut state).replace(watcher) };
        drop(state);
        drop(refused);
    }

    fn notify_rotation_changes(&self) {
        let changes = self.state().rotation_changes.clone();
        changes.notify_all();
    }

    // Lock

    fn notify_lock_changes(&self) {
        let changes = self.state().lock_changes.clone();
        changes.notify_all();
    }

    /// Reads the keyguard now, then again on every screen change the Runner pushes (the lock screen
    /// is a window: it raises the same accessibility events). One read in flight at a time; pushes
    /// that arrive during a read collapse into the next one.
    async fn start_keyguard_watch(&self, connection: &Arc<dyn AndroidRunnerSessionCapabilityConnection>) {
        let previous = self.state().keyguard_watcher.take();
        drop(previous);
        self.refresh_keyguard().await;
        let Some(changing) = capability_of::<dyn AndroidRunnerPushConnection, _>(connection) else {
            LOG.debug("android_device_keyguard_watch_unavailable", &[("serial", private(&self.serial))]);
            return;
        };
        let (this, clock) = (self.this.clone(), self.clock.clone());
        let watcher = OwnedTask::spawn(async move {
            let mut changes = match changing.pushes(AndroidRunnerPush::UiChanged).await {
                Ok(changes) => changes,
                Err(error) => {
                    LOG.debug("android_device_keyguard_watch_ended", &[("error", LogValue::error(&error))]);
                    return;
                }
            };
            while changes.next().await.is_some() {
                {
                    let Some(connection) = this.upgrade() else { return };
                    connection.refresh_keyguard().await;
                }
                clock.sleep_until(clock.now().saturating_add(Self::KEYGUARD_READ_SPACING_NANOSECONDS)).await;
            }
        });
        self.keep_watcher(watcher, |state| &mut state.keyguard_watcher);
    }

    /// One keyguard read; a change of lock state or of the window over the app is published.
    pub async fn refresh_keyguard(&self) {
        let command = self.adb_shell([AndroidKeyguardObservation::SHELL_SCRIPT], 64 * 1_024);
        let result = match self.command_runner.run(command, Self::KEYGUARD_READ_TIMEOUT).await {
            Ok(result) => result,
            Err(error) => {
                LOG.debug(
                    "android_device_keyguard_read_failed",
                    &[("serial", private(&self.serial)), ("error", private(error))],
                );
                return;
            }
        };
        let observation = result
            .termination
            .succeeded()
            .then(|| AndroidKeyguardObservation::parse(&result.standard_output))
            .flatten();
        match observation {
            Some(observation) => self.apply_keyguard(observation).await,
            None => LOG.debug(
                "android_device_keyguard_unreadable",
                &[
                    ("serial", private(&self.serial)),
                    ("termination", private(format_args!("{:?}", result.termination))),
                ],
            ),
        }
    }

    pub async fn apply_keyguard(&self, observation: AndroidKeyguardObservation) {
        let (before, showing_before) = {
            let mut state = self.state();
            let before = (state.lock_state(), state.keyguard.map(|keyguard| keyguard.keyguard_showing));
            state.keyguard = Some(observation);
            before
        };
        let overlay = observation.keyguard_showing.then(|| AndroidKeyguardObservation::KEYGUARD_OWNER.to_owned());
        self.application_context_provider.set_system_overlay(overlay).await;
        // The keyguard coming up or going away over an unlocked device (a swipe lock) is no lock
        // change, but the protected screen topic rides this signal too.
        if self.lock_state() != before || showing_before != Some(observation.keyguard_showing) {
            self.notify_lock_changes();
        }
    }

    // Screen

    /// The guest's `screencap`, checked against the geometry read just before. A turn between the
    /// two reads gets one fresh pair; nothing else is retried.
    async fn take_screenshot(&self) -> TrailResult<PlatformScreenshot> {
        let geometry = self.current_geometry().await?;
        match self.screenshot_using(&geometry).await {
            Err(error) if Self::is_rotation_geometry_mismatch(&error) => {
                let turned = self.current_geometry().await?;
                if turned == geometry {
                    return Err(error);
                }
                self.screenshot_using(&turned).await
            }
            captured => captured,
        }
    }

    async fn screenshot_using(&self, geometry: &ScreenGeometry) -> TrailResult<PlatformScreenshot> {
        self.screenshot_capturer
            .capture(&self.adb_path, &self.serial, geometry, self.operation_timeout, true, None)
            .await
    }

    fn is_rotation_geometry_mismatch(error: &TrailError) -> bool {
        error.code == TrailErrorCode::ProtocolMismatch
            && error
                .details
                .iter()
                .any(|detail| detail.key == "reason" && detail.value == "screenshot_pixel_size_mismatch")
    }

    fn stream_hub(&self) -> TrailResult<Arc<dyn AndroidScreenStreamHubbing>> {
        self.stream_hub.clone().ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Android screen streaming is unavailable for this Session.",
            )
            .detail("capability", "screenStream")
        })
    }

    /// The top-most window the device keeps out of capture (`FLAG_SECURE`), read over adb in one
    /// shell round trip, so it answers before the Runner too.
    async fn read_protected_screen(&self) -> TrailResult<Option<ProtectedScreen>> {
        let script = protected_screen_reader::shell_script();
        let command = self.adb_shell([script.as_str()], 256 * 1_024);
        let result = self
            .command_runner
            .run(command, self.operation_timeout.min(Duration::from_secs(5)))
            .await
            .map_err(|error| command_failure(&error, "android-protected-screen"))?;
        if !result.termination.succeeded() {
            DEVICE.debug(
                "android_device_protected_screen_read_failed",
                &[
                    ("serial", private(&self.serial)),
                    ("termination", private(format_args!("{:?}", result.termination))),
                ],
            );
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The Android device did not answer the protected screen read over adb.",
            )
            .retryable(true)
            .detail("operation", "android-protected-screen"));
        }
        Ok(protected_screen_reader::protected_screen(&result.standard_output, true))
    }

    fn display_geometry_reader(&self) -> AndroidDisplayGeometryReader {
        AndroidDisplayGeometryReader::new(
            &self.adb_path,
            &self.serial,
            self.command_runner.clone(),
            self.operation_timeout.min(Duration::from_secs(10)),
        )
    }

    /// The Runner's geometry once it is ready; before that, the same geometry read over adb.
    async fn current_geometry(&self) -> TrailResult<ScreenGeometry> {
        match self.runner_phase() {
            AndroidDeviceRunnerPhase::Ready(connection) => connection.screen_geometry().await,
            AndroidDeviceRunnerPhase::Locked | AndroidDeviceRunnerPhase::Unlocking => {
                self.display_geometry_reader().read().await.map_err(display_read_error)
            }
            AndroidDeviceRunnerPhase::Failed(error) => Err(error),
        }
    }

    async fn capture_perception_observation(
        &self,
        request: &PerceptionRequest,
    ) -> TrailResult<PlatformPerceptionObservation> {
        // The admission goes with the capture: once the Runner has it, a caller that leaves does not
        // end it, and the teardown waits until the Runner returns.
        let admission = self.admit_operation()?;
        let connection = self.unlocked_runner("perception")?;
        let request = request.clone();
        self.reporting_disconnection(self.synchronization_gate.with_observation(async move {
            let _admission = admission;
            connection.capture_perception(request).await
        }))
        .await
    }

    // Admission

    fn admit_operation(&self) -> TrailResult<Admission> {
        let mut state = self.state();
        if state.is_closing {
            return Err(Self::session_closing());
        }
        state.active_operation_count += 1;
        Ok(Admission(self.this.clone()))
    }

    fn finish_operation(&self) {
        let mut state = self.state();
        // Every admission is counted before its guard exists, so the count cannot underflow.
        state.active_operation_count = state.active_operation_count.saturating_sub(1);
        if state.active_operation_count == 0 {
            self.operations_drained.notify_waiters();
        }
    }

    async fn wait_for_operations_to_drain(&self) {
        loop {
            // Created before the check: an operation that finishes in between still wakes it.
            let drained = self.operations_drained.notified();
            if self.state().active_operation_count == 0 {
                return;
            }
            drained.await;
        }
    }

    async fn admitted<T>(&self, operation: impl Future<Output = TrailResult<T>>) -> TrailResult<T> {
        let _admission = self.admit_operation()?;
        self.reporting_disconnection(operation).await
    }

    /// As [`Self::admitted`], for what needs the app on screen: refused while the lock screen is up.
    async fn admitted_unlocked<T>(
        &self,
        capability: &str,
        operation: impl Future<Output = TrailResult<T>>,
    ) -> TrailResult<T> {
        let _admission = self.admit_operation()?;
        if self.lock_state() != DeviceLockState::Unlocked {
            return Err(self.locked_error(capability));
        }
        self.reporting_disconnection(operation).await
    }

    /// What failed because the generation's route went away (the Runner's socket closes with the
    /// cable) is said as such: `device_disconnected`, never the Runner's own error. An action whose
    /// outcome is unknown keeps that code (it may have reached the device). Only a failure that can
    /// be the transport going away asks about the route: an ordinary failure (target not actionable,
    /// locked) is answered at once, without waiting for adb.
    async fn reporting_disconnection<T>(&self, operation: impl Future<Output = TrailResult<T>>) -> TrailResult<T> {
        match operation.await {
            Err(error) if Self::may_be_transport_loss(&error) && (self.route_lost)().await => {
                LOG.debug(
                    "android_device_route_lost",
                    &[("serial", private(&self.serial)), ("error", LogValue::error(&error))],
                );
                Err(error.disconnecting(&self.device_id))
            }
            outcome => outcome,
        }
    }

    /// The failures a lost transport surfaces as: the Runner unreachable or timing out, an action
    /// without outcome, or a host command that could not run.
    pub fn may_be_transport_loss(error: &TrailError) -> bool {
        matches!(
            error.code,
            TrailErrorCode::RunnerUnavailable | TrailErrorCode::Timeout | TrailErrorCode::ActionOutcomeUnknown
        ) || is_command_failure(error)
    }

    // Runner

    fn runner_is_ready(&self) -> bool {
        matches!(self.state().runner_phase, AndroidDeviceRunnerPhase::Ready(_))
    }

    fn runner(&self, capability: &str) -> TrailResult<Arc<dyn AndroidRunnerSessionCapabilityConnection>> {
        match self.runner_phase() {
            AndroidDeviceRunnerPhase::Ready(connection) => Ok(connection),
            AndroidDeviceRunnerPhase::Locked | AndroidDeviceRunnerPhase::Unlocking => {
                Err(self.locked_error(capability))
            }
            AndroidDeviceRunnerPhase::Failed(error) => Err(error),
        }
    }

    fn runner_if_ready(&self) -> TrailResult<Option<Arc<dyn AndroidRunnerSessionCapabilityConnection>>> {
        match self.runner_phase() {
            AndroidDeviceRunnerPhase::Ready(connection) => Ok(Some(connection)),
            AndroidDeviceRunnerPhase::Locked | AndroidDeviceRunnerPhase::Unlocking => Ok(None),
            AndroidDeviceRunnerPhase::Failed(error) => Err(error),
        }
    }

    /// The Runner, for what needs the app on screen: refused while the lock screen is up.
    fn unlocked_runner(&self, capability: &str) -> TrailResult<Arc<dyn AndroidRunnerSessionCapabilityConnection>> {
        let connection = self.runner(capability)?;
        if self.lock_state() != DeviceLockState::Unlocked {
            return Err(self.locked_error(capability));
        }
        Ok(connection)
    }

    async fn runner_pushes(&self, push: AndroidRunnerPush, capability: &str) -> TrailResult<EventStream<()>> {
        let connection = self.runner(capability)?;
        let Some(pushes) = capability_of::<dyn AndroidRunnerPushConnection, _>(&connection) else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                format!("This Android Runner does not signal {capability}."),
            ));
        };
        pushes.pushes(push).await
    }

    async fn runner_pushes_or_ready(&self, push: AndroidRunnerPush, capability: &str) -> TrailResult<EventStream<()>> {
        if self.state().is_closing {
            return Err(Self::session_closing());
        }
        if self.runner_is_ready() {
            return self.runner_pushes(push, capability).await;
        }
        Ok(self.runner_ready_signal())
    }

    /// One signal, then the end, when the Runner becomes ready; at once when it already is.
    fn runner_ready_signal(&self) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let mut state = self.state();
        if matches!(state.runner_phase, AndroidDeviceRunnerPhase::Ready(_)) {
            sender.send(());
            sender.finish();
        } else if state.is_closing {
            sender.finish();
        } else {
            state.runner_ready_waiters.push(sender);
        }
        stream
    }

    fn locked_error(&self, capability: &str) -> TrailError {
        if matches!(self.state().runner_phase, AndroidDeviceRunnerPhase::Unlocking) {
            return TrailError::device_unlocking(capability);
        }
        TrailError::device_locked(capability)
    }

    fn session_closing() -> TrailError {
        TrailError::new(TrailErrorCode::SessionStale, "The Android device Session is shutting down.").retryable(true)
    }

    /// `adb -s <serial> shell <arguments>`.
    fn adb_shell<'a>(
        &'a self,
        arguments: impl IntoIterator<Item = &'a str>,
        output_limit_bytes: usize,
    ) -> AndroidCommand {
        let target = ["-s", self.serial.as_str(), "shell"];
        let mut command = AndroidCommand::new(&self.adb_path, target.into_iter().chain(arguments));
        command.output_limit_bytes = output_limit_bytes;
        command
    }

    /// The sound of a recording, or why there is none: only Android 13 or later keeps playing while
    /// it is captured.
    async fn audio_source(&self) -> Result<Arc<AndroidScrcpyAudioSource>, ScreenVideoSoundUnavailableReason> {
        if !self.sounds.records_sound() {
            return Err(ScreenVideoSoundUnavailableReason::CaptureFailed);
        }
        let level = AndroidScrcpyAudioSource::sdk_level(&self.adb_path, &self.serial, &self.command_runner).await;
        if level.is_some_and(|level| level < AndroidScrcpyAudioSource::MINIMUM_SDK_LEVEL) {
            return Err(ScreenVideoSoundUnavailableReason::Android12OrEarlier);
        }
        let (Some(_), Some(artifact_provider)) = (level, self.scrcpy_artifact_provider.clone()) else {
            LOG.debug(
                "android_audio_unavailable",
                &[
                    ("serial", private(&self.serial)),
                    ("sdkLevelKnown", LogValue::public(level.is_some())),
                    ("artifactProvider", LogValue::public(self.scrcpy_artifact_provider.is_some())),
                ],
            );
            return Err(ScreenVideoSoundUnavailableReason::CaptureFailed);
        };
        let sounds = self.sounds.clone();
        Ok(Arc::new(AndroidScrcpyAudioSource::new(
            &self.adb_path,
            &self.serial,
            AndroidScrcpyAudioSource::random_session_id(),
            AndroidScrcpyAudioSourceDependencies {
                artifact_provider,
                tunnel_factory: adb_tunnel_factory(self.clock.clone()),
                process_factory: adb_process_factory(self.clock.clone()),
                clock: self.clock.clone(),
                host_now: Arc::new(move || sounds.host_nanoseconds()),
            },
        )))
    }

    /// A bounded adb round trip: what a Session without its Runner yet stands on.
    async fn ping_host(&self) -> TrailResult<()> {
        let command = self.adb_shell(["getprop", "sys.boot_completed"], 4 * 1_024);
        let result = self
            .command_runner
            .run(command, self.operation_timeout.min(Duration::from_secs(5)))
            .await
            .map_err(|error| command_failure(&error, "android-host-ping"))?;
        if !result.termination.succeeded() || result.standard_output.trim() != "1" {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The Android device did not answer over adb.",
            )
            .retryable(true)
            .detail("operation", "android-host-ping"));
        }
        Ok(())
    }
}

impl Capabilities for AndroidDeviceSessionConnection {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request
            .offer::<dyn DeviceSessionConnection>(|| self.clone())
            .offer::<dyn ScreenOutputConnection>(|| self.clone())
            .offer::<dyn PerceptionOutputConnection>(|| self.clone())
            .offer::<dyn DeviceOrientationConnection>(|| self.clone())
            .offer::<dyn DeviceRotationLockConnection>(|| self.clone())
            .offer::<dyn DeviceRotationLockChangeObserving>(|| self.clone())
            .offer::<dyn ScreenStreamOutputConnection>(|| self.clone())
            .offer::<dyn ScreenVideoConnection>(|| self.clone())
            .offer::<dyn VisualOutputConnection>(|| self.clone())
            .offer::<dyn ProtectedScreenConnection>(|| self.clone())
            .offer::<dyn DeviceLockConnection>(|| self.clone())
            .offer::<dyn DeviceLockChangeObserving>(|| self.clone())
            .offer::<dyn ScreenContentChangeObserving>(|| self.clone())
            .offer::<dyn ScreenGeometryChangeObserving>(|| self.clone())
            .offer::<dyn SessionContextBindingConnection>(|| self.clone())
            .offer::<dyn AndroidMockLocationConnection>(|| self.clone());
        self.offer_input_capabilities(request);
        self.offer_application_capabilities(request);
        self.offer_tool_capabilities(request);
        self.offer_restore_capabilities(request);
    }
}

#[async_trait]
impl DeviceSessionConnection for AndroidDeviceSessionConnection {
    async fn ping(&self) -> TrailResult<()> {
        self.ping_runner_or_host().await
    }

    async fn confirm_lease_readiness(&self) -> TrailResult<()> {
        self.confirm_runner_lease_readiness().await
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        self.shut_down().await
    }
}

impl SessionContextBindingConnection for AndroidDeviceSessionConnection {
    fn bind_session(&self, context: SessionConnectionContext) {
        *self.session_context.lock().unwrap_or_else(PoisonError::into_inner) = Some(context);
    }
}

#[async_trait]
impl DeviceOrientationConnection for AndroidDeviceSessionConnection {
    async fn set_device_orientation(&self, orientation: DevicePhysicalOrientation) -> TrailResult<()> {
        self.turn_device(orientation).await
    }
}

#[async_trait]
impl DeviceRotationLockConnection for AndroidDeviceSessionConnection {
    async fn rotation_lock(&self) -> TrailResult<DeviceRotationLock> {
        self.admitted(async { self.rotation()?.state().await }).await
    }

    async fn set_rotation_automatic(&self, automatic: bool) -> TrailResult<()> {
        self.admitted(async { self.rotation()?.set_automatic(automatic).await }).await?;
        self.notify_rotation_changes();
        Ok(())
    }
}

#[async_trait]
impl DeviceRotationLockChangeObserving for AndroidDeviceSessionConnection {
    /// The Runner's settings push (`Settings.System.ACCELEROMETER_ROTATION` and `USER_ROTATION`)
    /// plus this Session's own changes. The push needs the Runner, so before it (a device locked
    /// since its boot) the signal does not exist and the observer reads on its own interval.
    async fn rotation_lock_changes(&self) -> TrailResult<EventStream<()>> {
        let state = self.state();
        if state.is_closing {
            return Err(Self::session_closing());
        }
        if !matches!(state.runner_phase, AndroidDeviceRunnerPhase::Ready(_)) {
            drop(state);
            return Err(self.locked_error("rotation lock changes"));
        }
        Ok(state.rotation_changes.changes(None))
    }
}

#[async_trait]
impl DeviceLockConnection for AndroidDeviceSessionConnection {
    async fn device_lock_state(&self) -> DeviceLockState {
        self.lock_state()
    }
}

#[async_trait]
impl DeviceLockChangeObserving for AndroidDeviceSessionConnection {
    async fn device_lock_changes(&self) -> TrailResult<EventStream<()>> {
        let state = self.state();
        if state.is_closing {
            return Err(Self::session_closing());
        }
        Ok(state.lock_changes.changes(None))
    }
}

#[async_trait]
impl ProtectedScreenConnection for AndroidDeviceSessionConnection {
    async fn protected_screen(&self) -> TrailResult<Option<ProtectedScreen>> {
        self.admitted(self.read_protected_screen()).await
    }

    /// scrcpy and `screencap` both draw `FLAG_SECURE` windows black on a real device.
    fn capture_shows_protected_screens(&self) -> bool {
        false
    }
}

#[async_trait]
impl ScreenOutputConnection for AndroidDeviceSessionConnection {
    async fn screen_geometry(&self) -> TrailResult<ScreenGeometry> {
        self.admitted(self.current_geometry()).await
    }

    async fn capture_screenshot(&self) -> TrailResult<PlatformScreenshot> {
        self.admitted(self.take_screenshot()).await
    }
}

#[async_trait]
impl PerceptionOutputConnection for AndroidDeviceSessionConnection {
    async fn capture_perception(&self, request: &PerceptionRequest) -> TrailResult<PlatformPerceptionObservation> {
        self.capture_perception_observation(request).await
    }
}

#[async_trait]
impl ScreenStreamOutputConnection for AndroidDeviceSessionConnection {
    async fn open_screen_stream(&self) -> TrailResult<Arc<dyn PlatformScreenStreamSubscription>> {
        let _admission = self.admit_operation()?;
        let stream_hub = self.stream_hub()?;
        let geometry = self.reporting_disconnection(self.current_geometry()).await?;
        stream_hub.open_screen_stream(geometry)
    }
}

#[async_trait]
impl ScreenVideoConnection for AndroidDeviceSessionConnection {
    async fn start_screen_video(
        &self,
        request: ScreenVideoRequest,
    ) -> TrailResult<Arc<dyn PlatformScreenVideoRecording>> {
        let _admission = self.admit_operation()?;
        let stream_hub = self.stream_hub()?;
        let geometry = self.reporting_disconnection(self.current_geometry()).await?;
        let subscription = AndroidScreenVideoRecording::open_subscription(stream_hub.as_ref(), geometry)?;
        // Decided before the recorder starts, so the second server's setup overlaps the video's
        // wait for its first keyframe.
        let source = match request.sound {
            true => Some(self.audio_source().await),
            false => None,
        };
        let detach = match &source {
            Some(Ok(source)) => {
                source.begin();
                let source = source.clone();
                let detach: ScreenVideoDetach = Box::new(move || async move { source.stop().await }.boxed());
                Some(detach)
            }
            _ => None,
        };
        let continues = request.continuing.is_some();
        let recorder = self
            .reporting_disconnection(AndroidScreenVideoRecording::start_recorder(
                request,
                subscription,
                self.clock.clone(),
                self.sounds.clone(),
                detach,
            ))
            .await?;
        if let Some(sound) = recorder.sound() {
            match source {
                Some(Ok(source)) => source.attach(sound),
                // A video that continues keeps the sound it already has.
                Some(Err(_)) if continues => sound.mark_interrupted(),
                Some(Err(reason)) => sound.abandon(reason),
                None => {}
            }
        }
        Ok(recorder)
    }
}

#[async_trait]
impl VisualOutputConnection for AndroidDeviceSessionConnection {
    async fn open_visual_observation(&self) -> TrailResult<Box<dyn PlatformVisualObservationSubscription>> {
        let _admission = self.admit_operation()?;
        let stream_hub = self.stream_hub()?;
        let geometry = self.reporting_disconnection(self.current_geometry()).await?;
        let upstream: Arc<dyn PlatformVisualObservationSubscription> =
            Arc::from(stream_hub.open_visual_observation(geometry)?);
        Ok(Box::new(AndroidSynchronizationVisualSubscription::new(upstream, self.synchronization_gate.clone())))
    }
}

#[async_trait]
impl ScreenContentChangeObserving for AndroidDeviceSessionConnection {
    async fn screen_content_changes(&self) -> TrailResult<EventStream<()>> {
        self.runner_pushes(AndroidRunnerPush::UiChanged, "screen changes").await
    }
}

#[async_trait]
impl ScreenGeometryChangeObserving for AndroidDeviceSessionConnection {
    /// A turn relayouts every window, which the Runner's screen change push carries.
    async fn screen_geometry_changes(&self) -> TrailResult<EventStream<()>> {
        self.screen_content_changes().await
    }
}

#[cfg(test)]
mod tests;
