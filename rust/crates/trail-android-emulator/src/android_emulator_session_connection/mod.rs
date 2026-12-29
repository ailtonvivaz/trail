//! The Runtime connection of one Android Emulator Session generation.

mod element_observation;
mod microphone;
mod screen_reader;
#[cfg(test)]
mod tests;

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;

use async_trait::async_trait;
use futures_util::future::{BoxFuture, FutureExt, Shared};
use tokio::sync::Notify;
use trail_android::command::{AndroidCommand, CommandRunner, CommandTermination, SharedCommandRunner};
use trail_android::display_geometry_reader::AndroidDisplayGeometryReader;
use trail_android::log::{DISPLAY, RUNNER as LOG};
use trail_android::{
    AndroidApplicationContextProvider, AndroidApplicationProvider, AndroidHostFrameCapturing,
    AndroidScreenshotCapturer, AndroidSubprocessApplicationContextEventStreamOpener,
    AndroidSynchronizationObservationGate, AndroidSynchronizationVisualSubscription, AndroidTalkBackObservation,
    AndroidTalkBackRestoreFiles, protected_screen_reader, screen_reader_touch_routing, single_display,
};
use trail_android_control::{AndroidEmulatorControlling, AndroidEmulatorSensor};
use trail_android_runner::{
    AndroidRunnerAccessibilityHitTest, AndroidRunnerAccessibilitySnapshot, AndroidRunnerAccessibilityToolsConnection,
    AndroidRunnerClipboardToolsConnection, AndroidRunnerPush, AndroidRunnerPushConnection,
    AndroidRunnerRegionalSupported, AndroidRunnerRegionalToolsConnection, AndroidRunnerScreenReaderConnection,
    AndroidRunnerScreenReaderEvents, AndroidRunnerSessionCapabilityConnection, AndroidRunnerSessionCleanup,
    with_android_runner_timeout,
};
use trail_android_stream::{AndroidEmulatorAudioSource, AndroidScreenStreamHubbing, AndroidScreenVideoRecording};
use trail_application::{
    ApplicationConnection, ApplicationContextConnection, ApplicationContextObservationStream, ApplicationDetails,
    ApplicationIcon, ApplicationLaunchOptions, InstalledApplication,
};
use trail_base::{
    Buffering, Capabilities, CapabilityRequest, DeviceId, EventSender, EventStream, OnDrop, OwnedTask, SharedClock,
    TrailError, TrailErrorCode, TrailResult, capability_of, event_stream, run_to_completion,
};
use trail_device::{
    ApplicationInventoryChangeObserving, DeviceFoldChangeObserving, DeviceFoldChangeRequest, DeviceFoldConnection,
    DeviceFoldDrive, DeviceFoldState, DeviceLocationChangeObserving, DeviceLockConnection, DeviceLockErrors,
    DeviceLockState, DeviceOrientationConnection, DeviceRestartErrors, DeviceRestartInSessionConnection,
    DeviceRestartResult, DeviceScreenReaderSpeechChangeObserving, HeldOrientation, ProtectedScreen,
    ProtectedScreenConnection, RegionalSettingsChangeObserving, RuntimePermissionChangeObserving,
    ScreenContentChangeObserving, ScreenGeometryChangeObserving, SystemSettingsChangeObserving,
};
use trail_logging::LogValue;
use trail_runtime::{
    ApplicationContextObservation, DeviceFrameOutputConnection, DevicePhysicalOrientation, DeviceSessionConnection,
    ElementGrounding, HardwareButton, HardwareButtonPhase, InputConnection, InteractivePointerContact,
    InteractivePointerEvent, InteractivePointerPhase, NormalizedPoint, PerceptionOutputConnection, PerceptionRequest,
    PerformedTouch, PhysicalInputAction, PlatformActionResult, PlatformDeviceFrame, PlatformInputAction,
    PlatformInputActionRequest, PlatformPerceptionObservation, PlatformScreenVideoRecording, PlatformScreenshot,
    PlatformVisualObservationSubscription, ScreenGeometry, ScreenOutputConnection, ScreenVideoConnection,
    ScreenVideoRequest, SessionTeardownReport, VisualOutputConnection,
};
use trail_screen_recording::{ScreenVideoDetach, ScreenVideoSoundFiles, UnavailableScreenVideoSoundFiles};
use trail_stream::{PlatformScreenStreamSubscription, ScreenStreamOutputConnection};

use crate::android_device_frame_resolver::{AndroidAVDDeviceFrameResolver, AndroidDeviceFrameResolving};
use crate::android_emulator_input_driver::{
    AndroidEmulatorInputDriver, AndroidEmulatorInputFactory, AndroidEmulatorInputLayout,
    AndroidEmulatorInputLayoutReader,
};
use crate::android_emulator_talkback_keyboard::AndroidEmulatorTalkBackKeyboard;
use crate::command_pipe::{AndroidCommandPipeOpening, AndroidSubprocessPipeOpener};
use crate::fold::AndroidHostFoldController;
use trail_android::{command_failure, display_read_error};

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every critical section here leaves the state whole, so a panic elsewhere cannot corrupt it.
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Where the Session's Runner is. A device with a screen lock keeps its user's storage locked
/// after boot, and Android does not start the Runner (not direct-boot aware) until its user
/// unlocks it: the Session then comes up `Locked`, turns `Unlocking` when the unlock is seen and
/// the Runner starts, and `Ready` once it answers. A Runner that cannot start after the unlock
/// leaves the Session `Failed`; its ping then fails and the Runtime retires it. A restart from
/// Trail reboots the device inside the Session (`Rebooting`): the Runner is gone until the new
/// boot, which comes up `Locked` or `Unlocking` like a new Session would.
#[derive(Clone)]
pub enum AndroidSessionRunnerPhase {
    Locked,
    Unlocking,
    Rebooting,
    Ready(Arc<dyn AndroidRunnerSessionCapabilityConnection>),
    Failed(TrailError),
}

/// The reboot of a restart inside the Session.
pub type AndroidSessionReboot = Arc<dyn Fn() -> BoxFuture<'static, TrailResult<DeviceRestartResult>> + Send + Sync>;
/// Brings a Runner back on the new boot (or the unlock watcher on a locked one); returns whether
/// the new boot is locked.
pub type AndroidSessionRunnerResume =
    Arc<dyn Fn(Arc<AndroidEmulatorSessionConnection>, Option<String>) -> BoxFuture<'static, bool> + Send + Sync>;

/// The provider's half of a restart inside the Session: the reboot itself, and bringing a Runner
/// back on the new boot (or the unlock watcher on a locked one).
#[derive(Clone)]
pub struct AndroidSessionRestarter {
    pub reboot: AndroidSessionReboot,
    pub resume_runner: AndroidSessionRunnerResume,
}

/// Opens the Emulator control the Session reads and overrides (sensors, GPS, status).
pub type AndroidEmulatorControlFactory =
    Arc<dyn Fn() -> TrailResult<Arc<dyn AndroidEmulatorControlling>> + Send + Sync>;

/// What a Session connection is made of. [`AndroidEmulatorSessionConnectionParts::new`] fills the
/// providers a test does not replace.
pub struct AndroidEmulatorSessionConnectionParts {
    pub connection: Option<Arc<dyn AndroidRunnerSessionCapabilityConnection>>,
    pub cleanup: Arc<AndroidRunnerSessionCleanup>,
    pub screenshot_capturer: Arc<AndroidScreenshotCapturer>,
    pub adb_path: PathBuf,
    pub serial: String,
    pub screenshot_deadline_nanoseconds: u64,
    /// Reads the AVD's skin for the device frame, apart from the media pipeline.
    pub device_frame_resolver: Arc<dyn AndroidDeviceFrameResolving>,
    pub avd_name: String,
    pub stream_hub: Option<Arc<dyn AndroidScreenStreamHubbing>>,
    pub synchronization_gate: AndroidSynchronizationObservationGate,
    pub application_provider: Arc<AndroidApplicationProvider>,
    pub application_context_provider: AndroidApplicationContextProvider,
    pub command_runner: SharedCommandRunner,
    pub pipe_opener: Arc<dyn AndroidCommandPipeOpening>,
    /// The fold authority of a real two-panel foldable (Pixel Fold family); `None` for every
    /// other device, whose fold calls fail `capability_unavailable`. Owned by this generation: its
    /// Emulator connection closes with the Session.
    pub fold: Option<Arc<AndroidHostFoldController>>,
    /// The generation's gRPC connection to the Emulator (owned and closed by cleanup), as the
    /// input it injects before the Runner is ready. `None` only in tests that never touch that
    /// input.
    pub emulator_input: Option<AndroidEmulatorInputFactory>,
    /// The same connection as the sensors, GPS and status it reads and overrides (shake, held
    /// orientation).
    pub emulator_control: Option<AndroidEmulatorControlFactory>,
    /// The Emulator's host frame over that same connection, the first screenshot source.
    pub host_frame: Option<Arc<dyn AndroidHostFrameCapturing>>,
    /// Writes the sound of a recording.
    pub sounds: Arc<dyn ScreenVideoSoundFiles>,
    pub clock: SharedClock,
}

impl AndroidEmulatorSessionConnectionParts {
    pub fn new(
        connection: Option<Arc<dyn AndroidRunnerSessionCapabilityConnection>>,
        cleanup: Arc<AndroidRunnerSessionCleanup>,
        adb_path: impl Into<PathBuf>,
        serial: impl Into<String>,
        screenshot_deadline_nanoseconds: u64,
        command_runner: SharedCommandRunner,
        clock: SharedClock,
    ) -> Self {
        let adb_path = adb_path.into();
        let serial = serial.into();
        Self {
            connection,
            cleanup,
            screenshot_capturer: Arc::new(AndroidScreenshotCapturer::new()),
            application_provider: Arc::new(AndroidApplicationProvider::new(
                &adb_path,
                &serial,
                None,
                command_runner.clone(),
            )),
            application_context_provider: AndroidApplicationContextProvider::with_sources(
                &serial,
                &adb_path,
                command_runner.clone(),
                Arc::new(AndroidSubprocessApplicationContextEventStreamOpener::default()),
                clock.clone(),
                1,
            ),
            adb_path,
            serial,
            screenshot_deadline_nanoseconds,
            device_frame_resolver: Arc::new(AndroidAVDDeviceFrameResolver::default()),
            avd_name: "unknown".to_owned(),
            stream_hub: None,
            synchronization_gate: AndroidSynchronizationObservationGate::new(),
            command_runner,
            pipe_opener: Arc::new(AndroidSubprocessPipeOpener),
            fold: None,
            emulator_input: None,
            emulator_control: None,
            host_frame: None,
            sounds: Arc::new(UnavailableScreenVideoSoundFiles),
            clock,
        }
    }
}

struct State {
    runner_phase: AndroidSessionRunnerPhase,
    /// Signals opened without the Runner (locked, rebooting) that end once it is ready, so their
    /// observer opens them again with the Runner's pushes (`runner_ready_signal`).
    runner_ready_waiters: Vec<EventSender<()>>,
    /// How this Session reboots its device and brings a Runner back (the provider's); `None`
    /// makes the restart fail `capability_unavailable`.
    restarter: Option<AndroidSessionRestarter>,
    /// Where this device's TalkBack restore record lives; set once after publication.
    talkback_restore: Option<(DeviceId, AndroidTalkBackRestoreFiles)>,
    /// The native panel and interface rotation for the Emulator's input, read over ADB at most
    /// once per `INPUT_LAYOUT_LIFETIME_NANOSECONDS`: an interactive drag sends a touch per frame.
    input_layout: Option<(AndroidEmulatorInputLayout, u64)>,
    /// TalkBack as the guest reports it, read at most once per
    /// `SCREEN_READER_STATE_LIFETIME_NANOSECONDS` (it runs before every input). Dropped on every
    /// change Trail makes.
    talkback_observation: Option<(AndroidTalkBackObservation, u64)>,
    /// TalkBack `versionName` per package, read once per Session (it picks the keymap).
    talkback_versions: HashMap<String, String>,
    is_closing: bool,
    /// The live pointer gesture in flight and the fingers still down (as of the last frame). It
    /// always runs on the Emulator's gRPC `sendTouch`.
    pointer_gesture: Option<(String, Vec<InteractivePointerContact>)>,
    active_operation_count: usize,
    shutdown: Option<Shared<BoxFuture<'static, SessionTeardownReport>>>,
}

impl State {
    fn set_runner_phase(&mut self, phase: AndroidSessionRunnerPhase) {
        self.runner_phase = phase;
        if matches!(self.runner_phase, AndroidSessionRunnerPhase::Ready(_)) {
            for waiter in self.runner_ready_waiters.drain(..) {
                waiter.send(());
                waiter.finish();
            }
        }
    }
}

/// Public Runtime connection whose shutdown includes both channel and Instrumentation resources.
///
/// The warm Runner owns Geometry, Perception and Input. Screenshot remains a bounded host-side
/// ADB operation so that no PNG ever crosses the Runner control protocol. A pixel-size mismatch
/// may be the one transient read-only rotation race; it receives exactly one fresh geometry plus
/// screenshot attempt. All operations share one Session admission lifetime, and all other errors
/// deliberately escape unchanged for the Runtime's retirement policy.
///
/// Before the Runner is ready (a locked device) the screen stays fully usable: geometry is read
/// over ADB, the stream and screenshots work, and touch and keyboard input go through the
/// Emulator's gRPC so the user can unlock the device through the mirror. What only the Runner
/// can do fails with `device_not_ready` / `device_locked` until it is ready.
pub struct AndroidEmulatorSessionConnection {
    this: Weak<Self>,
    cleanup: Arc<AndroidRunnerSessionCleanup>,
    screenshot_capturer: Arc<AndroidScreenshotCapturer>,
    adb_path: PathBuf,
    serial: String,
    screenshot_deadline_nanoseconds: u64,
    device_frame_resolver: Arc<dyn AndroidDeviceFrameResolving>,
    avd_name: String,
    clock: SharedClock,
    stream_hub: Option<Arc<dyn AndroidScreenStreamHubbing>>,
    synchronization_gate: AndroidSynchronizationObservationGate,
    application_provider: Arc<AndroidApplicationProvider>,
    application_context_provider: AndroidApplicationContextProvider,
    command_runner: SharedCommandRunner,
    fold: Option<Arc<AndroidHostFoldController>>,
    emulator_input: Option<AndroidEmulatorInputFactory>,
    emulator_control: Option<AndroidEmulatorControlFactory>,
    sounds: Arc<dyn ScreenVideoSoundFiles>,
    host_frame: Option<Arc<dyn AndroidHostFrameCapturing>>,
    talkback_keyboard: AndroidEmulatorTalkBackKeyboard,
    state: Mutex<State>,
    /// Woken when the last admitted operation finishes.
    operations_drained: Notify,
}

/// The keyboard for TalkBack's Meta shortcuts, plugged over ADB.
fn talkback_keyboard(parts: &AndroidEmulatorSessionConnectionParts) -> AndroidEmulatorTalkBackKeyboard {
    const NAME: &str = AndroidEmulatorTalkBackKeyboard::NAME;
    let (opener, adb_path, serial) = (parts.pipe_opener.clone(), parts.adb_path.clone(), parts.serial.clone());
    let open = move || opener.open(AndroidCommand::new(&adb_path, ["-s", serial.as_str(), "shell", "hid - 2>&1"]));
    let (runner, adb_path, serial) = (parts.command_runner.clone(), parts.adb_path.clone(), parts.serial.clone());
    let is_listed = move || {
        let script = format!("dumpsys input | grep -m1 -F '{NAME}'; true");
        let mut command = AndroidCommand::new(&adb_path, ["-s", serial.as_str(), "shell", script.as_str()]);
        command.output_limit_bytes = 8 * 1_024;
        let runner = runner.clone();
        async move {
            let result = runner
                .run(command, Duration::from_secs(3))
                .await
                .map_err(|error| command_failure(&error, "android-talkback-keyboard"))?;
            Ok(result.standard_output.contains(NAME))
        }
        .boxed()
    };
    AndroidEmulatorTalkBackKeyboard::new(Arc::new(open), Arc::new(is_listed), parts.clock.clone())
}

/// One admitted operation: part of the Session's lifetime until it is dropped.
struct Admission<'a>(&'a AndroidEmulatorSessionConnection);

impl Drop for Admission<'_> {
    fn drop(&mut self) {
        self.0.finish_operation();
    }
}

/// An admission that moves into work which runs on after its caller is gone (a capture the
/// Runner has started, input that always ends, a sensor put back): the Session's teardown waits
/// for that work as for any admitted operation.
struct OwnedAdmission(Weak<AndroidEmulatorSessionConnection>);

impl Drop for OwnedAdmission {
    fn drop(&mut self) {
        // A connection already gone has no teardown left waiting.
        if let Some(connection) = self.0.upgrade() {
            connection.finish_operation();
        }
    }
}

impl AndroidEmulatorSessionConnection {
    const INPUT_LAYOUT_LIFETIME_NANOSECONDS: u64 = 1_000_000_000;
    const SCREEN_READER_STATE_LIFETIME_NANOSECONDS: u64 = 1_000_000_000;

    pub fn new(parts: AndroidEmulatorSessionConnectionParts) -> Arc<Self> {
        let talkback_keyboard = talkback_keyboard(&parts);
        let runner_phase = parts.connection.map_or(AndroidSessionRunnerPhase::Locked, AndroidSessionRunnerPhase::Ready);
        Arc::new_cyclic(|this| Self {
            this: this.clone(),
            cleanup: parts.cleanup,
            screenshot_capturer: parts.screenshot_capturer,
            adb_path: parts.adb_path,
            serial: parts.serial,
            screenshot_deadline_nanoseconds: parts.screenshot_deadline_nanoseconds,
            device_frame_resolver: parts.device_frame_resolver,
            avd_name: parts.avd_name,
            clock: parts.clock,
            stream_hub: parts.stream_hub,
            synchronization_gate: parts.synchronization_gate,
            application_provider: parts.application_provider,
            application_context_provider: parts.application_context_provider,
            command_runner: parts.command_runner,
            fold: parts.fold,
            emulator_input: parts.emulator_input,
            emulator_control: parts.emulator_control,
            sounds: parts.sounds,
            host_frame: parts.host_frame,
            talkback_keyboard,
            state: Mutex::new(State {
                runner_phase,
                runner_ready_waiters: Vec::new(),
                restarter: None,
                talkback_restore: None,
                input_layout: None,
                talkback_observation: None,
                talkback_versions: HashMap::new(),
                is_closing: false,
                pointer_gesture: None,
                active_operation_count: 0,
                shutdown: None,
            }),
            operations_drained: Notify::new(),
        })
    }

    fn state(&self) -> MutexGuard<'_, State> {
        locked(&self.state)
    }

    fn runner_phase(&self) -> AndroidSessionRunnerPhase {
        self.state().runner_phase.clone()
    }

    fn shutting_down() -> TrailError {
        TrailError::new(TrailErrorCode::RunnerUnavailable, "The Android Emulator Session is shutting down.")
            .retryable(true)
    }

    // Admission

    fn admit_operation(&self) -> TrailResult<Admission<'_>> {
        self.count_admission()?;
        Ok(Admission(self))
    }

    /// An admission the operation's detached part takes with it.
    fn admit_owned_operation(&self) -> TrailResult<OwnedAdmission> {
        self.count_admission()?;
        Ok(OwnedAdmission(self.this.clone()))
    }

    /// One more admission for work an admitted operation hands to a task of its own. The caller's
    /// admission is still held, so the teardown's drain cannot have finished: no closing check,
    /// and the operation already admitted is never refused halfway.
    fn extend_admission(&self) -> OwnedAdmission {
        self.state().active_operation_count += 1;
        OwnedAdmission(self.this.clone())
    }

    fn count_admission(&self) -> TrailResult<()> {
        let mut state = self.state();
        if state.is_closing {
            return Err(Self::shutting_down());
        }
        state.active_operation_count += 1;
        Ok(())
    }

    /// Emulator input that always ends, even when its caller is gone, holding an admission of
    /// its own until the last step: the teardown never closes the Emulator connection under it.
    async fn run_input_to_completion<T: Send + 'static>(
        &self,
        steps: impl Future<Output = TrailResult<T>> + Send + 'static,
    ) -> TrailResult<T> {
        let admission = self.extend_admission();
        run_to_completion(async move {
            let _admission = admission;
            steps.await
        })
        .await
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

    // Lifecycle

    /// The Runner's round trip once it is ready; before that, an ADB round trip proves the host
    /// substrate the locked Session runs on (the stream, screenshots and input).
    async fn ping_runner_or_host(&self) -> TrailResult<()> {
        let _admission = self.admit_operation()?;
        match self.runner_phase() {
            AndroidSessionRunnerPhase::Ready(connection) => connection.ping().await,
            AndroidSessionRunnerPhase::Locked | AndroidSessionRunnerPhase::Unlocking => self.ping_host().await,
            // ADB drops out while the guest reboots; the restart itself bounds the boot.
            AndroidSessionRunnerPhase::Rebooting => Ok(()),
            AndroidSessionRunnerPhase::Failed(error) => Err(error),
        }
    }

    /// Lease fence: a locked Session's stream and input need no Runner.
    async fn confirm_runner_lease_readiness(&self) -> TrailResult<()> {
        let _admission = self.admit_operation()?;
        match self.runner_phase() {
            AndroidSessionRunnerPhase::Ready(connection) => connection.ping().await,
            AndroidSessionRunnerPhase::Locked
            | AndroidSessionRunnerPhase::Unlocking
            | AndroidSessionRunnerPhase::Rebooting => Ok(()),
            AndroidSessionRunnerPhase::Failed(error) => Err(error),
        }
    }

    /// Set once by the provider after publication.
    pub fn attach_restarter(&self, restarter: AndroidSessionRestarter) {
        self.state().restarter = Some(restarter);
    }

    fn talkback_restore_target(&self) -> Option<(DeviceId, AndroidTalkBackRestoreFiles)> {
        self.state().talkback_restore.clone()
    }

    /// Set once by the provider after publication; puts back TalkBack a dead daemon left on.
    pub async fn attach_talkback_restore(&self, device_id: DeviceId, files: AndroidTalkBackRestoreFiles) {
        self.state().talkback_restore = Some((device_id.clone(), files.clone()));
        trail_android::restore_talkback(
            self,
            trail_android::AndroidTalkBackRestoreMoment::Acquisition,
            &device_id,
            &files,
        )
        .await;
    }

    /// The new boot is up: `Locked` waits for its user, `Unlocking` while the Runner starts.
    pub fn finish_reboot(&self, locked: bool) {
        let mut state = self.state();
        if !matches!(state.runner_phase, AndroidSessionRunnerPhase::Rebooting) {
            return;
        }
        state.set_runner_phase(if locked {
            AndroidSessionRunnerPhase::Locked
        } else {
            AndroidSessionRunnerPhase::Unlocking
        });
    }

    /// The device was unlocked and the Runner is starting.
    pub fn begin_unlocking(&self) {
        let mut state = self.state();
        if matches!(state.runner_phase, AndroidSessionRunnerPhase::Locked) {
            state.set_runner_phase(AndroidSessionRunnerPhase::Unlocking);
        }
    }

    /// The Runner started after the unlock. The stream keeps running across the switch; input
    /// moves to the Runner from here on.
    pub fn activate_runner(&self, connection: Arc<dyn AndroidRunnerSessionCapabilityConnection>) {
        let mut state = self.state();
        match state.runner_phase {
            AndroidSessionRunnerPhase::Locked | AndroidSessionRunnerPhase::Unlocking => {
                state.set_runner_phase(AndroidSessionRunnerPhase::Ready(connection));
            }
            AndroidSessionRunnerPhase::Ready(_)
            | AndroidSessionRunnerPhase::Failed(_)
            | AndroidSessionRunnerPhase::Rebooting => {
                drop(state);
                debug_log("android_runner_activation_ignored", vec![("serial", private(&self.serial))]);
            }
        }
    }

    /// The Runner could not start after the unlock: the Session fails its next ping.
    pub fn fail_runner(&self, error: TrailError) {
        let mut state = self.state();
        if matches!(state.runner_phase, AndroidSessionRunnerPhase::Locked | AndroidSessionRunnerPhase::Unlocking) {
            state.set_runner_phase(AndroidSessionRunnerPhase::Failed(error));
        }
    }

    /// Reboots the device with the Session alive: the Runner goes first (absence proven), the
    /// stream, its Emulator connection and every lease stay, so the mirror shows the boot. Once the
    /// new boot is ready the Session comes back like a new one would: `Unlocking` while its Runner
    /// starts, or `Locked` until its user unlocks it.
    async fn restart_device_in_session(&self) -> TrailResult<DeviceRestartResult> {
        let restarter = {
            let mut state = self.state();
            if state.is_closing {
                return Err(Self::shutting_down());
            }
            let Some(restarter) = state.restarter.clone() else {
                return Err(TrailError::new(
                    TrailErrorCode::CapabilityUnavailable,
                    "This Android Session cannot restart its device in place.",
                )
                .detail("capability", "restartInSession"));
            };
            match &state.runner_phase {
                AndroidSessionRunnerPhase::Rebooting => {
                    return Err(TrailError::new(TrailErrorCode::DeviceNotReady, "The device is already restarting.")
                        .retryable(true)
                        .detail("reason", TrailError::DEVICE_RESTARTING_REASON));
                }
                AndroidSessionRunnerPhase::Failed(error) => return Err(error.clone()),
                _ => {}
            }
            state.set_runner_phase(AndroidSessionRunnerPhase::Rebooting);
            restarter
        };
        debug_log("android_session_restart_begin", vec![("serial", private(&self.serial))]);
        let released = self.cleanup.release_runner().await;
        if !released.resource_absence_proven {
            let mut error = TrailError::new(
                TrailErrorCode::RunnerUnavailable,
                "The Android Runner could not be stopped before the restart.",
            )
            .retryable(true);
            for failure in released.failures.iter().take(4) {
                error = error.detail("cleanupResource", failure.resource.as_str());
            }
            self.state().set_runner_phase(AndroidSessionRunnerPhase::Failed(error.clone()));
            return Err(error);
        }
        let result = match (restarter.reboot)().await {
            Ok(result) => result,
            Err(error) => {
                debug_log(
                    "android_session_restart_failed",
                    vec![("serial", private(&self.serial)), ("code", LogValue::public(error.code))],
                );
                self.state().set_runner_phase(AndroidSessionRunnerPhase::Failed(error.clone()));
                return Err(error);
            }
        };
        if self.state().is_closing {
            return Ok(result);
        }
        self.application_context_provider.device_rebooted();
        let Some(this) = self.this.upgrade() else { return Ok(result) };
        let locked = (restarter.resume_runner)(this, result.device.boot_identity.clone()).await;
        debug_log(
            "android_session_restart_booted",
            vec![("serial", private(&self.serial)), ("locked", private(locked))],
        );
        Ok(result)
    }

    // Screen

    async fn read_screen_geometry(&self) -> TrailResult<ScreenGeometry> {
        let _admission = self.admit_operation()?;
        self.current_geometry().await
    }

    async fn take_screenshot(&self) -> TrailResult<PlatformScreenshot> {
        let _admission = self.admit_operation()?;
        let deadline = self.clock.now().saturating_add(self.screenshot_deadline_nanoseconds);
        let initial_geometry = self.screenshot_geometry(deadline).await?;
        match self.capture_screenshot_using(&initial_geometry, deadline).await {
            Err(error) if Self::is_rotation_geometry_mismatch(&error) => {
                // A device can rotate between the authenticated screen read and `adb screencap`.
                // This is read-only, so one fresh pair is safe. Do not retry PNG validity, ADB,
                // timeout, cancellation, Runner, or semantic errors.
                let rotated_geometry = self.screenshot_geometry(deadline).await?;
                if rotated_geometry == initial_geometry {
                    return Err(error);
                }
                self.capture_screenshot_using(&rotated_geometry, deadline).await
            }
            captured => captured,
        }
    }

    async fn capture_perception_observation(
        &self,
        request: &PerceptionRequest,
    ) -> TrailResult<PlatformPerceptionObservation> {
        // The admission goes with the capture: once the Runner has it, a caller that leaves does
        // not end it, and the teardown waits until the Runner returns.
        let admission = self.admit_owned_operation()?;
        let connection = self.runner("perception")?;
        let request = request.clone();
        let mut observation = self
            .synchronization_gate
            .with_observation(async move {
                let _admission = admission;
                connection.capture_perception(request).await
            })
            .await?;
        if self.fold.is_none() {
            return Ok(observation);
        }
        observation.geometry = Self::without_runner_display(&observation.geometry)?;
        Ok(observation)
    }

    /// A foldable's display is the lit panel's (`AndroidHostFoldController::decorate`), never the
    /// Runner's single-panel one: an observation the fold does not decorate goes without one.
    fn without_runner_display(geometry: &ScreenGeometry) -> TrailResult<ScreenGeometry> {
        single_display::without_display(geometry)
    }

    /// The top-most window the guest keeps out of capture (`FLAG_SECURE`), read over ADB in one
    /// shell round trip, so it answers while the device is locked (no Runner) too.
    async fn read_protected_screen(&self) -> TrailResult<Option<ProtectedScreen>> {
        let _admission = self.admit_operation()?;
        let script = protected_screen_reader::shell_script();
        let mut command = AndroidCommand::new(&self.adb_path, ["-s", self.serial.as_str(), "shell", script.as_str()]);
        command.output_limit_bytes = 256 * 1_024;
        let result = self
            .command_runner
            .run(command, Duration::from_nanos(self.screenshot_deadline_nanoseconds.min(5_000_000_000)))
            .await
            .map_err(|error| command_failure(&error, "android-protected-screen"))?;
        if !result.termination.succeeded() {
            debug_log(
                "android_protected_screen_read_failed",
                vec![
                    ("serial", private(&self.serial)),
                    ("termination", private(describe(result.termination))),
                    ("stderr", private(prefix(&result.standard_error, 240))),
                ],
            );
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The Android Emulator did not answer the protected screen read over ADB.",
            )
            .retryable(true)
            .detail("operation", "android-protected-screen"));
        }
        Ok(protected_screen_reader::protected_screen(&result.standard_output, false))
    }

    // Runner tools

    async fn accessibility_tools_supported(&self) -> TrailResult<bool> {
        let _admission = self.admit_operation()?;
        let Some(connection) = self.runner_if_ready()? else { return Ok(false) };
        let Some(tools) = capability_of::<dyn AndroidRunnerAccessibilityToolsConnection, _>(&connection) else {
            return Ok(false);
        };
        tools.supports_accessibility_tools().await
    }

    async fn accessibility_tree(
        &self,
        maximum_node_count: i64,
        maximum_depth: i64,
    ) -> TrailResult<AndroidRunnerAccessibilitySnapshot> {
        let admission = self.admit_owned_operation()?;
        let tools = self.runner_tool::<dyn AndroidRunnerAccessibilityToolsConnection>("accessibility")?;
        let mut snapshot = self
            .synchronization_gate
            .with_observation(async move {
                let _admission = admission;
                tools.capture_accessibility_tree(maximum_node_count, maximum_depth).await
            })
            .await?;
        if self.fold.is_none() {
            return Ok(snapshot);
        }
        snapshot.geometry = Self::without_runner_display(&snapshot.geometry)?;
        Ok(snapshot)
    }

    async fn accessibility_hit_test(
        &self,
        point: NormalizedPoint,
        maximum_node_count: i64,
        maximum_depth: i64,
    ) -> TrailResult<AndroidRunnerAccessibilityHitTest> {
        let admission = self.admit_owned_operation()?;
        let tools = self.runner_tool::<dyn AndroidRunnerAccessibilityToolsConnection>("accessibility")?;
        let mut hit = self
            .synchronization_gate
            .with_observation(async move {
                let _admission = admission;
                tools.hit_test_accessibility(point, maximum_node_count, maximum_depth).await
            })
            .await?;
        if self.fold.is_none() {
            return Ok(hit);
        }
        hit.geometry = Self::without_runner_display(&hit.geometry)?;
        Ok(hit)
    }

    async fn clipboard_tools_supported(&self, write: bool) -> TrailResult<bool> {
        let _admission = self.admit_operation()?;
        let Some(connection) = self.runner_if_ready()? else { return Ok(false) };
        let Some(tools) = capability_of::<dyn AndroidRunnerClipboardToolsConnection, _>(&connection) else {
            return Ok(false);
        };
        if write { tools.supports_clipboard_write().await } else { tools.supports_clipboard_tools().await }
    }

    async fn regional_tools_supported(&self) -> TrailResult<bool> {
        let _admission = self.admit_operation()?;
        let Some(connection) = self.runner_if_ready()? else { return Ok(false) };
        let Some(tools) = capability_of::<dyn AndroidRunnerRegionalToolsConnection, _>(&connection) else {
            return Ok(false);
        };
        tools.supports_regional_tools().await
    }

    /// The ready Runner as the tool trait `T`, or the error that says why it is not there.
    fn runner_tool<T: ?Sized + 'static>(&self, capability: &str) -> TrailResult<Arc<T>> {
        let connection = self.runner(capability)?;
        capability_of::<T, _>(&connection).ok_or_else(|| Self::runner_tool_capability_unavailable(capability))
    }

    // Stream

    async fn screen_stream(&self) -> TrailResult<Arc<dyn PlatformScreenStreamSubscription>> {
        let _admission = self.admit_operation()?;
        let Some(stream_hub) = self.stream_hub.clone() else { return Err(Self::stream_capability_unavailable()) };
        let geometry = self.current_geometry().await?;
        stream_hub.open_screen_stream(geometry)
    }

    async fn visual_observation(&self) -> TrailResult<Box<dyn PlatformVisualObservationSubscription>> {
        let _admission = self.admit_operation()?;
        let Some(stream_hub) = self.stream_hub.clone() else { return Err(Self::stream_capability_unavailable()) };
        let geometry = self.current_geometry().await?;
        let upstream: Arc<dyn PlatformVisualObservationSubscription> =
            Arc::from(stream_hub.open_visual_observation(geometry)?);
        Ok(Box::new(AndroidSynchronizationVisualSubscription::new(upstream, self.synchronization_gate.clone())))
    }

    // Input

    async fn perform_input_request(&self, request: PlatformInputActionRequest) -> TrailResult<PlatformActionResult> {
        let _admission = self.admit_operation()?;
        if request.action == PlatformInputAction::Physical(PhysicalInputAction::Shake) {
            return self.perform_shake(&request.action_id).await;
        }
        // Hardware keys exist below the guest: the Emulator injects them whatever the Runner's
        // phase, as the device's own buttons would be pressed.
        if let PlatformInputAction::Physical(PhysicalInputAction::PressButton { .. }) = &request.action {
            return self.perform_locked_input(&request).await;
        }
        // A key with modifiers goes in below the guest too, whatever the Runner's phase: the
        // Emulator holds each modifier down around the key (`chord`), as a hardware keyboard does;
        // the Runner's key injection carries no meta state.
        if let PlatformInputAction::Physical(PhysicalInputAction::PressKey { modifiers, .. }) = &request.action
            && !modifiers.is_empty()
        {
            if matches!(self.runner_phase(), AndroidSessionRunnerPhase::Rebooting) {
                return Err(TrailError::device_restarting("input"));
            }
            return self.perform_locked_input(&request).await;
        }
        // Several fingers go in below the guest too, whatever the Runner's phase: the Emulator's
        // `sendTouch` takes them all at once (MT0), and TalkBack sees them as fingers on the glass.
        if let PlatformInputAction::Physical(PhysicalInputAction::MultiTouch(gesture)) = &request.action {
            if matches!(self.runner_phase(), AndroidSessionRunnerPhase::Rebooting) {
                return Err(TrailError::device_restarting("input"));
            }
            let started = self.clock.now();
            let driver = self.locked_input_driver()?;
            let gesture = gesture.clone();
            let touches = self.run_input_to_completion(async move { driver.multi_touch(gesture).await }).await?;
            return Ok(PlatformActionResult {
                resolution: None,
                resolution_nanoseconds: 0,
                dispatch_nanoseconds: self.clock.now().wrapping_sub(started),
                touches,
            });
        }
        match self.runner_phase() {
            AndroidSessionRunnerPhase::Ready(connection) => {
                // With TalkBack on, touch goes in as a finger on the glass, below the guest, so the
                // screen reader sees it exactly as on a device: a tap moves its focus, a double tap
                // activates. The Runner injects past the accessibility filter.
                if let Some(reader) = self.screen_reader_touch_request(&request).await? {
                    if reader.two_fingers
                        && let PlatformInputAction::Physical(PhysicalInputAction::Swipe { from, to, duration }) =
                            &reader.request.action
                    {
                        let started = self.clock.now();
                        let driver = self.screen_reader_input_driver()?;
                        let (from, to, nanoseconds) = (*from, *to, duration.milliseconds.wrapping_mul(1_000_000));
                        self.run_input_to_completion(
                            async move { driver.two_finger_swipe(from, to, nanoseconds).await },
                        )
                        .await?;
                        return Ok(PlatformActionResult {
                            resolution: None,
                            resolution_nanoseconds: 0,
                            dispatch_nanoseconds: self.clock.now().wrapping_sub(started),
                            touches: Vec::new(),
                        });
                    }
                    return self.perform_locked_input(&reader.request).await;
                }
                match connection.perform_input(request.clone()).await {
                    Err(error) if error.code == TrailErrorCode::TargetNotActionable => {
                        // The keyguard's PIN/password entry is no editable field to accessibility,
                        // so the Runner types nothing there ("no focused editable field"). Keys
                        // reach it, as on the locked phase: retry through the Emulator, only for
                        // keyboard input refused before anything was typed, and only while the lock
                        // screen's entry is up.
                        let PlatformInputAction::Physical(action) = &request.action else { return Err(error) };
                        if !Self::is_keyboard_input(action) {
                            return Err(error);
                        }
                        let asks_for_credential =
                            self.read_protected_screen().await?.is_some_and(|screen| screen.kind.asks_for_credential());
                        if !asks_for_credential {
                            return Err(error);
                        }
                        debug_log("android_lock_screen_keyboard_via_emulator", vec![("serial", private(&self.serial))]);
                        self.perform_locked_input(&request).await
                    }
                    performed => performed,
                }
            }
            AndroidSessionRunnerPhase::Locked | AndroidSessionRunnerPhase::Unlocking => {
                self.perform_locked_input(&request).await
            }
            AndroidSessionRunnerPhase::Rebooting => Err(TrailError::device_restarting("input")),
            AndroidSessionRunnerPhase::Failed(error) => Err(error),
        }
    }

    pub fn is_keyboard_input(action: &PhysicalInputAction) -> bool {
        matches!(action, PhysicalInputAction::TypeFocused { .. } | PhysicalInputAction::PressKey { .. })
    }

    /// A hardware button a person holds live, injected by the Emulator below the guest whatever
    /// the Runner's phase.
    async fn hardware_button(&self, button: HardwareButton, phase: HardwareButtonPhase) -> TrailResult<()> {
        let _admission = self.admit_operation()?;
        if matches!(self.runner_phase(), AndroidSessionRunnerPhase::Rebooting) {
            return Err(TrailError::device_restarting("hardwareButton"));
        }
        self.locked_input_driver()?.perform_button(button, phase).await
    }

    async fn interactive_pointer(&self, event: InteractivePointerEvent) -> TrailResult<()> {
        let _admission = self.admit_operation()?;
        match self.runner_phase() {
            AndroidSessionRunnerPhase::Rebooting => return Err(TrailError::device_restarting("interactivePointer")),
            AndroidSessionRunnerPhase::Failed(error) => return Err(error),
            _ => {}
        }
        let active = self.state().pointer_gesture.as_ref().map(|(gesture_id, _)| gesture_id.clone());
        match active {
            Some(gesture_id) if gesture_id == event.gesture_id => self.send_pointer(&event).await,
            Some(_) => {
                Err(TrailError::new(TrailErrorCode::ClaimConflict, "An interactive pointer gesture is already active."))
            }
            None => self.begin_pointer_gesture(&event).await,
        }
    }

    /// Every live pointer gesture, one finger or several, goes through the Emulator's gRPC
    /// `sendTouch`: panel touch, below the guest; ~13 ms per frame vs ~75 ms through the Runner.
    /// The Runner takes no part in it (no engine fallback).
    async fn begin_pointer_gesture(&self, event: &InteractivePointerEvent) -> TrailResult<()> {
        if !event.contacts.iter().all(|contact| contact.phase == InteractivePointerPhase::Began) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The interactive pointer phase is stale or out of order.",
            ));
        }
        self.send_pointer(event).await
    }

    /// Sends one frame and keeps the gesture's fingers; the final frame ends it, also when it
    /// fails (keeping it would refuse every next touch).
    async fn send_pointer(&self, event: &InteractivePointerEvent) -> TrailResult<()> {
        let sent = async {
            self.log_emulator_pointer(event).await;
            self.locked_input_driver()?.perform_pointer(event).await
        }
        .await;
        if let Err(error) = sent {
            if event.is_final() {
                self.state().pointer_gesture = None;
            }
            return Err(error);
        }
        self.state().pointer_gesture = if event.is_final() {
            None
        } else {
            Some((
                event.gesture_id.clone(),
                event
                    .contacts
                    .iter()
                    .filter(|contact| {
                        contact.phase != InteractivePointerPhase::Ended
                            && contact.phase != InteractivePointerPhase::Cancelled
                    })
                    .cloned()
                    .collect(),
            ))
        };
        Ok(())
    }

    /// Where the fingers were asked and where they go in the Emulator's touch space: the trail of
    /// a multi-finger report, end to end with the mirror's own log. Only the frames that change the
    /// finger set (a finger down or up) and only when more than one finger is involved.
    /// Diagnostic only: a failed layout read must never keep any frame from being sent.
    async fn log_emulator_pointer(&self, event: &InteractivePointerEvent) {
        if event.finger_count() <= 1
            || !event.contacts.iter().any(|contact| contact.phase != InteractivePointerPhase::Moved)
        {
            return;
        }
        match self.current_input_layout().await {
            Ok(layout) => {
                let asked: Vec<String> = event
                    .contacts
                    .iter()
                    .map(|contact| {
                        format!(
                            "{}:({:.3},{:.3}){}",
                            contact.id,
                            contact.point.x,
                            contact.point.y,
                            pointer_phase_name(contact.phase)
                        )
                    })
                    .collect();
                let sent: Vec<String> = event
                    .points()
                    .into_iter()
                    .map(|point| {
                        let (x, y) = layout.touch_coordinate(point);
                        format!("({x},{y})")
                    })
                    .collect();
                debug_log(
                    "android_multi_finger_pointer",
                    vec![
                        ("gesture", private(&event.gesture_id)),
                        ("fingers", private(event.finger_count())),
                        ("asked", private(asked.join(" "))),
                        ("sent", private(sent.join(" "))),
                        ("touchSpace", private(format_args!("{}x{}", layout.touch_width, layout.touch_height))),
                        ("native", private(format_args!("{}x{}", layout.native_width, layout.native_height))),
                        ("rotation", private(layout.surface_rotation)),
                    ],
                );
            }
            Err(error) => debug_log(
                "android_multi_finger_pointer",
                vec![
                    ("gesture", private(&event.gesture_id)),
                    ("layout_unreadable", LogValue::public(true)),
                    ("error", private(&error)),
                ],
            ),
        }
    }

    /// Lifts the fingers of a live pointer gesture still down; best-effort, logged.
    async fn lift_pointer_gesture(&self) {
        let Some((gesture_id, contacts)) = self.state().pointer_gesture.take() else { return };
        let lifted = async {
            let contacts = contacts
                .iter()
                .map(|contact| {
                    InteractivePointerContact::new(contact.id, InteractivePointerPhase::Ended, contact.point)
                })
                .collect::<TrailResult<Vec<_>>>()?;
            let lift = InteractivePointerEvent::new(gesture_id.clone(), u64::MAX, contacts)?;
            self.locked_input_driver()?.perform_pointer(&lift).await
        }
        .await;
        if let Err(error) = lifted {
            LOG.debug(
                "android_pointer_gesture_release_failed",
                &[("gesture", private(&gesture_id)), ("error", LogValue::error(&error))],
            );
        }
    }

    /// Physical input before the Runner is ready is injected by the Emulator; element input needs
    /// the Runner's view of the screen.
    async fn perform_locked_input(&self, request: &PlatformInputActionRequest) -> TrailResult<PlatformActionResult> {
        let PlatformInputAction::Physical(action) = &request.action else {
            return Err(self.locked_error("elementInput"));
        };
        let started = self.clock.now();
        let driver = self.locked_input_driver()?;
        let steps = action.clone();
        self.run_input_to_completion(async move { driver.perform(steps).await }).await?;
        // The touch it made, for an element action routed here (the screen reader's finger): the
        // Runtime shows and records it.
        Ok(PlatformActionResult {
            resolution: None,
            resolution_nanoseconds: 0,
            dispatch_nanoseconds: self.clock.now().wrapping_sub(started),
            touches: PerformedTouch::from_action(action, 0).into_iter().collect(),
        })
    }

    fn locked_input_driver(&self) -> TrailResult<AndroidEmulatorInputDriver> {
        let Some(input) = self.emulator_input.clone() else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Input before the Android Runner is ready needs the Emulator's control connection.",
            )
            .detail("capability", "lockedInput"));
        };
        let this = self.this.clone();
        let layout: AndroidEmulatorInputLayoutReader = Arc::new(move || {
            let this = this.clone();
            Box::pin(async move {
                match this.upgrade() {
                    Some(connection) => connection.current_input_layout().await,
                    None => Err(Self::shutting_down()),
                }
            })
        });
        Ok(AndroidEmulatorInputDriver { input, layout, clock: self.clock.clone() })
    }

    async fn current_input_layout(&self) -> TrailResult<AndroidEmulatorInputLayout> {
        let cached = self.state().input_layout;
        if let Some((layout, read_at)) = cached
            && self.clock.now().wrapping_sub(read_at) < Self::INPUT_LAYOUT_LIFETIME_NANOSECONDS
        {
            return Ok(layout);
        }
        let (geometry, surface_rotation) =
            self.display_geometry_reader().read_with_rotation().await.map_err(display_read_error)?;
        let touch_panel = match &self.emulator_input {
            None => None,
            Some(input) => match input() {
                Ok(input) => input.touch_panel(),
                Err(error) => {
                    // The touch that follows fails on the same connection; the layout falls back
                    // to the panel.
                    debug_log(
                        "android_emulator_touch_panel_read_failed",
                        vec![("serial", private(&self.serial)), ("error", private(&error))],
                    );
                    None
                }
            },
        };
        let layout = AndroidEmulatorInputLayout::from_upright(&geometry, surface_rotation, touch_panel)?;
        self.state().input_layout = Some((layout, self.clock.now()));
        Ok(layout)
    }

    /// The touch a person would make for `request` while TalkBack explores by touch (see
    /// `screen_reader_touch_routing`).
    async fn screen_reader_touch_request(
        &self,
        request: &PlatformInputActionRequest,
    ) -> TrailResult<Option<screen_reader_touch_routing::Plan>> {
        screen_reader_touch_routing::plan(
            request,
            async || self.screen_reader_explores_touch().await,
            async || Ok(self.current_geometry().await?.viewport_in_screen_points),
        )
        .await
    }

    /// Whether TalkBack (or any service) explores by touch: `touch_exploration_enabled`, read over
    /// ADB and kept briefly, since an interactive drag asks once per frame and TalkBack itself
    /// takes ~2.5 s to bind. A failed read counts as off, logged: input then keeps its usual path.
    async fn screen_reader_explores_touch(&self) -> bool {
        match self.observe_talkback().await {
            Ok(observation) => observation.explores_touch,
            Err(error) => {
                debug_log(
                    "android_screen_reader_state_read_failed",
                    vec![("serial", private(&self.serial)), ("error", private(&error))],
                );
                false
            }
        }
    }

    /// One ADB round trip for TalkBack's install, enablement and touch exploration, cached for
    /// `SCREEN_READER_STATE_LIFETIME_NANOSECONDS`.
    pub async fn observe_talkback(&self) -> TrailResult<AndroidTalkBackObservation> {
        let cached = self.state().talkback_observation.clone();
        if let Some((observation, read_at)) = cached
            && self.clock.now().wrapping_sub(read_at) < Self::SCREEN_READER_STATE_LIFETIME_NANOSECONDS
        {
            return Ok(observation);
        }
        let script = AndroidTalkBackObservation::shell_script();
        let mut command = AndroidCommand::new(&self.adb_path, ["-s", self.serial.as_str(), "shell", script.as_str()]);
        command.output_limit_bytes = 8 * 1_024;
        let result = self
            .command_runner
            .run(command, Duration::from_secs(3))
            .await
            .map_err(|error| command_failure(&error, "android-talkback-state"))?;
        if !result.termination.succeeded() {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The Android Emulator did not answer the screen reader read over ADB.",
            )
            .retryable(true)
            .detail("operation", "android-talkback-state"));
        }
        let observation = AndroidTalkBackObservation::from_shell_output(&result.standard_output);
        self.state().talkback_observation = Some((observation.clone(), self.clock.now()));
        Ok(observation)
    }

    pub fn forget_talkback_observation(&self) {
        self.state().talkback_observation = None;
    }

    /// One `adb shell` script for the screen reader, inside the Session's lifetime.
    pub async fn shell(&self, script: &str, operation: &'static str) -> TrailResult<String> {
        let _admission = self.admit_operation()?;
        let mut command = AndroidCommand::new(&self.adb_path, ["-s", self.serial.as_str(), "shell", script]);
        command.output_limit_bytes = 64 * 1_024;
        let result = self
            .command_runner
            .run(command, Duration::from_secs(10))
            .await
            .map_err(|error| command_failure(&error, operation))?;
        if !result.termination.succeeded() {
            debug_log(
                "android_screen_reader_shell_failed",
                vec![
                    ("serial", private(&self.serial)),
                    ("operation", private(operation)),
                    ("termination", private(describe(result.termination))),
                    ("stderr", private(prefix(&result.standard_error, 240))),
                ],
            );
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The Android Emulator did not answer over ADB.",
            )
            .retryable(true)
            .detail("operation", operation));
        }
        Ok(result.standard_output)
    }

    /// The Emulator's own input, which TalkBack's input filter sees (the Runner's injection
    /// bypasses it).
    pub fn screen_reader_input_driver(&self) -> TrailResult<AndroidEmulatorInputDriver> {
        self.locked_input_driver()
    }

    async fn perform_shake(&self, action_id: &str) -> TrailResult<PlatformActionResult> {
        let resolution_started = self.clock.now();
        match self.runner_phase() {
            AndroidSessionRunnerPhase::Ready(connection) => connection.ping().await?,
            _ => self.ping_host().await?,
        }
        let resolution_finished = self.clock.now();
        let dispatch_started = resolution_finished;
        let control = self.sensor_control()?;
        // Shake around the way the device is held, and put it back that way: a shake must not
        // turn a device held in landscape upright.
        let held = self.held_gravity().await;
        // The teardown waits until the sensor is back, however the caller ends.
        let admission = Arc::new(self.extend_admission());
        let restore = {
            let (control, serial, action_id) = (control.clone(), self.serial.clone(), action_id.to_owned());
            move || {
                let (control, serial, action_id) = (control.clone(), serial.clone(), action_id.clone());
                let admission = admission.clone();
                async move {
                    let _admission = admission;
                    if let Err(error) =
                        control.set_sensor(AndroidEmulatorSensor::Acceleration, held.acceleration()).await
                    {
                        debug_log(
                            "android_shake_restore_failed",
                            vec![
                                ("serial", private(&serial)),
                                ("action_id", private(&action_id)),
                                ("error.type", LogValue::error_type(&error)),
                            ],
                        );
                    }
                }
            }
        };
        // Cleanup must outlive caller cancellation once a sensor mutation may have been sent.
        let abandoned = OnDrop::new({
            let restore = restore.clone();
            move || {
                tokio::spawn(restore());
            }
        });
        let mut primary: TrailResult<()> = Ok(());
        for value in held.shake_samples() {
            if let Err(error) = control.set_sensor(AndroidEmulatorSensor::Acceleration, value).await {
                primary = Err(error);
                break;
            }
            self.clock.sleep_until(self.clock.now().saturating_add(60_000_000)).await;
        }
        abandoned.disarm();
        run_to_completion(restore()).await;
        if let Err(error) = primary {
            return Err(TrailError::new(
                TrailErrorCode::ActionOutcomeUnknown,
                "Android Shake may have executed, but its sensor sequence did not complete.",
            )
            .detail("actionId", action_id)
            .detail("cause", std::any::type_name_of_val(&error)));
        }
        Ok(PlatformActionResult {
            resolution: None,
            resolution_nanoseconds: resolution_finished - resolution_started,
            dispatch_nanoseconds: self.clock.now() - dispatch_started,
            touches: Vec::new(),
        })
    }

    /// Holds the device in `orientation` by setting the emulator's accelerometer, the sensor the
    /// guest turns its interface by (an app or the home screen that keeps portrait does not turn,
    /// as on a phone). The Runner reads the same sensor back into the screen geometry.
    ///
    /// A foldable turns through its Emulator model rotation instead (the fold controller), the one
    /// its poses hold: the accelerometer follows it and the orientation reads back from the host.
    async fn hold_orientation(&self, orientation: DevicePhysicalOrientation) -> TrailResult<()> {
        let _admission = self.admit_operation()?;
        if let Some(fold) = &self.fold
            && fold.can_drive_model()
        {
            return fold.set_orientation(orientation).await;
        }
        let gravity = AndroidHeldGravity::new(orientation.validated_held()?)?;
        self.sensor_control()?.set_sensor(AndroidEmulatorSensor::Acceleration, gravity.acceleration()).await
    }

    fn require_fold(&self) -> TrailResult<Arc<AndroidHostFoldController>> {
        self.fold.clone().ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "This Android device has a single built-in display and no fold to read or move (generic foldable profiles only crop one display on the host).",
            )
            .detail("capability", "fold")
            .detail("reason", "single_built_in_display")
        })
    }

    /// The way the device is held now, as the Runner reads its accelerometer; upright when the
    /// reading is unavailable or flat (a shake then swings around upright).
    async fn held_gravity(&self) -> AndroidHeldGravity {
        // Only the Runner reads the accelerometer back; before it is ready, upright.
        let AndroidSessionRunnerPhase::Ready(connection) = self.runner_phase() else {
            return AndroidHeldGravity::UPRIGHT;
        };
        match connection.screen_geometry().await {
            Ok(geometry) => AndroidHeldGravity::reported(geometry.device_physical_orientation),
            Err(error) => {
                debug_log(
                    "android_held_orientation_unavailable",
                    vec![("serial", private(&self.serial)), ("error.type", LogValue::error_type(&error))],
                );
                AndroidHeldGravity::UPRIGHT
            }
        }
    }

    fn audio_source(&self) -> Option<Arc<AndroidEmulatorAudioSource>> {
        let Some(control) = self.emulator_control.clone() else {
            debug_log(
                "android_emulator_audio_unavailable",
                vec![("serial", private(&self.serial)), ("reason", LogValue::public("no_control_endpoint"))],
            );
            return None;
        };
        let sounds = self.sounds.clone();
        Some(Arc::new(AndroidEmulatorAudioSource::new(
            &self.serial,
            Arc::new(move || sounds.host_nanoseconds()),
            Arc::new(move || Ok(control()?.audio_packets())),
        )))
    }

    /// The Emulator's gRPC control for the sensors; there is no console fallback.
    fn sensor_control(&self) -> TrailResult<Arc<dyn AndroidEmulatorControlling>> {
        let Some(control) = &self.emulator_control else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The Android Emulator's control endpoint is not available. Restart the device from Trail.",
            )
            .detail("reason", "emulator_control_endpoint_unavailable"));
        };
        control()
    }

    // Shutdown

    async fn shut_down(&self) -> SessionTeardownReport {
        let task = {
            let mut state = self.state();
            match &state.shutdown {
                Some(task) => task.clone(),
                None => {
                    // From here every new public operation fails fast, while already-admitted
                    // reads are allowed to finish before Runner teardown.
                    state.is_closing = true;
                    self.synchronization_gate.close();
                    let Some(this) = self.this.upgrade() else {
                        return SessionTeardownReport::new(false, Vec::new());
                    };
                    let task = tokio::spawn(async move {
                        this.application_context_provider.stop().await;
                        this.wait_for_operations_to_drain().await;
                        this.lift_pointer_gesture().await;
                        this.talkback_keyboard.unplug().await;
                        if let Some(fold) = &this.fold {
                            fold.close().await;
                        }
                        // The Metro `adb reverse` rules Trail made for this Session go with it.
                        this.application_provider.release_dev_server_reverses().await;
                        this.cleanup.run().await
                    })
                    .map(|joined| {
                        joined.unwrap_or_else(|error| {
                            LOG.debug("android_session_shutdown_task_failed", &[("cause", private(error))]);
                            SessionTeardownReport::new(false, Vec::new())
                        })
                    })
                    .boxed()
                    .shared();
                    state.shutdown = Some(task.clone());
                    task
                }
            }
        };
        task.await
    }

    /// Internal observation seam for deterministic lifecycle tests.
    #[cfg(test)]
    fn has_begun_shutdown_for_testing(&self) -> bool {
        self.state().is_closing
    }

    async fn capture_screenshot_using(
        &self,
        geometry: &ScreenGeometry,
        deadline: u64,
    ) -> TrailResult<PlatformScreenshot> {
        let timeout = Duration::from_nanos(self.remaining_nanoseconds(deadline)?);
        let host_capture_trusted = self.fold.as_ref().is_none_or(|fold| fold.is_host_capture_trusted());
        self.screenshot_capturer
            .capture(&self.adb_path, &self.serial, geometry, timeout, host_capture_trusted, self.host_frame.as_ref())
            .await
    }

    async fn screenshot_geometry(&self, deadline: u64) -> TrailResult<ScreenGeometry> {
        let remaining = Duration::from_nanos(self.remaining_nanoseconds(deadline)?);
        let fold = self.fold.clone();
        match self.runner_phase() {
            AndroidSessionRunnerPhase::Ready(connection) => {
                with_android_runner_timeout(remaining, "android-screenshot-geometry", self.clock.as_ref(), async {
                    Self::decorated(connection.screen_geometry().await?, fold.as_deref()).await
                })
                .await
            }
            AndroidSessionRunnerPhase::Locked | AndroidSessionRunnerPhase::Unlocking => {
                let reader = self.display_geometry_reader();
                with_android_runner_timeout(remaining, "android-screenshot-geometry", self.clock.as_ref(), async {
                    Self::decorated(reader.read().await.map_err(display_read_error)?, fold.as_deref()).await
                })
                .await
            }
            AndroidSessionRunnerPhase::Rebooting => Err(TrailError::device_restarting("screenGeometry")),
            AndroidSessionRunnerPhase::Failed(error) => Err(error),
        }
    }

    /// A foldable's geometry carries the lit panel's display and the model's physical orientation.
    async fn decorated(
        geometry: ScreenGeometry,
        fold: Option<&AndroidHostFoldController>,
    ) -> TrailResult<ScreenGeometry> {
        match fold {
            None => Ok(geometry),
            Some(fold) => fold.decorate(geometry).await,
        }
    }

    /// The Runner's geometry once it is ready; before that, the same geometry read over ADB.
    async fn current_geometry(&self) -> TrailResult<ScreenGeometry> {
        let measured = match self.runner_phase() {
            AndroidSessionRunnerPhase::Ready(connection) => connection.screen_geometry().await?,
            AndroidSessionRunnerPhase::Locked | AndroidSessionRunnerPhase::Unlocking => {
                self.display_geometry_reader().read().await.map_err(display_read_error)?
            }
            AndroidSessionRunnerPhase::Rebooting => return Err(TrailError::device_restarting("screenGeometry")),
            AndroidSessionRunnerPhase::Failed(error) => return Err(error),
        };
        Self::decorated(measured, self.fold.as_deref()).await
    }

    fn display_geometry_reader(&self) -> AndroidDisplayGeometryReader {
        AndroidDisplayGeometryReader::new(
            &self.adb_path,
            &self.serial,
            self.command_runner.clone(),
            Duration::from_nanos(self.screenshot_deadline_nanoseconds.min(10_000_000_000)),
        )
    }

    /// The ready Runner, or the error that says why there is none.
    pub fn runner(&self, capability: &str) -> TrailResult<Arc<dyn AndroidRunnerSessionCapabilityConnection>> {
        match self.runner_phase() {
            AndroidSessionRunnerPhase::Ready(connection) => Ok(connection),
            AndroidSessionRunnerPhase::Locked | AndroidSessionRunnerPhase::Unlocking => {
                Err(self.locked_error(capability))
            }
            AndroidSessionRunnerPhase::Rebooting => Err(TrailError::device_restarting(capability)),
            AndroidSessionRunnerPhase::Failed(error) => Err(error),
        }
    }

    /// The ready Runner, `None` while the device is locked or unlocking.
    fn runner_if_ready(&self) -> TrailResult<Option<Arc<dyn AndroidRunnerSessionCapabilityConnection>>> {
        match self.runner_phase() {
            AndroidSessionRunnerPhase::Ready(connection) => Ok(Some(connection)),
            AndroidSessionRunnerPhase::Locked | AndroidSessionRunnerPhase::Unlocking => Ok(None),
            AndroidSessionRunnerPhase::Rebooting => Err(TrailError::device_restarting("screen")),
            AndroidSessionRunnerPhase::Failed(error) => Err(error),
        }
    }

    fn require_unlocked(&self, capability: &str) -> TrailResult<()> {
        self.runner(capability).map(|_| ())
    }

    fn locked_error(&self, capability: &str) -> TrailError {
        if matches!(self.runner_phase(), AndroidSessionRunnerPhase::Unlocking) {
            return TrailError::device_unlocking(capability);
        }
        TrailError::device_locked(capability)
    }

    /// A bounded ADB round trip: the transport the locked Session's stream and input ride on.
    async fn ping_host(&self) -> TrailResult<()> {
        let mut command =
            AndroidCommand::new(&self.adb_path, ["-s", self.serial.as_str(), "shell", "getprop", "sys.boot_completed"]);
        command.output_limit_bytes = 4 * 1_024;
        let result = self
            .command_runner
            .run(command, Duration::from_nanos(self.screenshot_deadline_nanoseconds.min(5_000_000_000)))
            .await
            .map_err(|error| command_failure(&error, "android-host-ping"))?;
        if !result.termination.succeeded() || result.standard_output.trim() != "1" {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The Android Emulator did not answer over ADB.",
            )
            .retryable(true)
            .detail("operation", "android-host-ping"));
        }
        Ok(())
    }

    fn remaining_nanoseconds(&self, deadline: u64) -> TrailResult<u64> {
        let now = self.clock.now();
        if now >= deadline {
            return Err(TrailError::new(
                TrailErrorCode::Timeout,
                "Android screenshot capture exhausted its total deadline.",
            )
            .retryable(true)
            .detail("operation", "android-screenshot"));
        }
        Ok(deadline - now)
    }

    fn is_rotation_geometry_mismatch(error: &TrailError) -> bool {
        error.code == TrailErrorCode::ProtocolMismatch
            && error
                .details
                .iter()
                .any(|detail| detail.key == "reason" && detail.value == "screenshot_pixel_size_mismatch")
    }

    fn stream_capability_unavailable() -> TrailError {
        TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "Android screen streaming is unavailable for this Session.",
        )
    }

    pub fn runner_tool_capability_unavailable(capability: &str) -> TrailError {
        TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "The Android Runner does not implement the requested Session tool capability.",
        )
        .detail("capability", capability)
    }

    // Runner pushes

    /// The ready Runner's push (see the Runner connection's `pushes`). Long-lived, so it is not
    /// an admitted operation; it ends with this Runner generation (a reboot, or a lock that
    /// replaces the Runner), and the observer opens it again.
    pub async fn runner_pushes(&self, push: AndroidRunnerPush, capability: &str) -> TrailResult<EventStream<()>> {
        let connection = self.runner(capability)?;
        let Some(pushes) = capability_of::<dyn AndroidRunnerPushConnection, _>(&connection) else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                format!("This Android Runner does not signal {capability}."),
            ));
        };
        pushes.pushes(push).await
    }

    /// `runner_pushes`, except that a Runner that is down for a while (locked, unlocking,
    /// rebooting) answers `runner_ready_signal`: one signal and the end once it is back, so the
    /// observer reads and opens the push again at once instead of on its retry backoff. Only for
    /// signals whose topic has no faster cadence while the Runner is down (the screen signal of the
    /// lock topics keeps failing, so they read every second).
    pub async fn runner_pushes_or_ready(
        &self,
        push: AndroidRunnerPush,
        capability: &str,
    ) -> TrailResult<EventStream<()>> {
        match self.runner_phase() {
            AndroidSessionRunnerPhase::Locked
            | AndroidSessionRunnerPhase::Unlocking
            | AndroidSessionRunnerPhase::Rebooting => Ok(self.runner_ready_signal()),
            AndroidSessionRunnerPhase::Ready(_) | AndroidSessionRunnerPhase::Failed(_) => {
                self.runner_pushes(push, capability).await
            }
        }
    }

    /// One signal, then the end, when the Runner becomes ready (after an unlock or a reboot); at
    /// once when it already is. A local state change, never a device round trip.
    pub fn runner_ready_signal(&self) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let mut state = self.state();
        if matches!(state.runner_phase, AndroidSessionRunnerPhase::Ready(_)) {
            sender.send(());
            sender.finish();
        } else {
            state.runner_ready_waiters.push(sender);
        }
        stream
    }

    /// The fold controller's change signal (Emulator posture notifications and this Session's own
    /// changes). Long-lived, so it is not an admitted operation; it ends when the controller
    /// closes with the Session.
    ///
    /// On top of it, the Runner's hinge sensor push (`runner.hinge.changed`: an angle moved inside
    /// one posture, from Extended Controls or `adb emu`) and its screen change push (a turn from
    /// the Emulator's window relayouts every window). The Emulator's gRPC has no stream for either
    /// (`streamPhysicalModel`/`streamSensor` are not implemented). The merged signal ends with the
    /// Runner generation, so the observer opens it again on the next one; without a ready Runner
    /// (locked, rebooting) only the posture signals until it is reopened.
    async fn fold_change_signals(&self) -> TrailResult<EventStream<()>> {
        let posture = self.require_fold()?.changes()?;
        let runner = async {
            Ok::<_, TrailError>(vec![
                self.runner_pushes(AndroidRunnerPush::HingeChanged, "hinge changes").await?,
                self.runner_pushes(AndroidRunnerPush::UiChanged, "screen changes").await?,
            ])
        }
        .await;
        match runner {
            Ok(runner) => {
                let mut streams = vec![posture];
                streams.extend(runner);
                Ok(AndroidChangeSignals::merged(streams))
            }
            Err(error) => {
                // Posture only for now; the signal ends when the Runner is ready, and its observer
                // opens it again with the hinge and screen pushes.
                DISPLAY.debug("android_fold_runner_signal_unavailable", &[("error", LogValue::error(&error))]);
                Ok(AndroidChangeSignals::merged(vec![posture, self.runner_ready_signal()]))
            }
        }
    }
}

fn describe(termination: CommandTermination) -> String {
    match termination {
        CommandTermination::Exited(code) => format!("exited({code})"),
        CommandTermination::Signaled(signal) => format!("signaled({signal})"),
    }
}

fn prefix(text: &str, characters: usize) -> &str {
    text.char_indices().nth(characters).map_or(text, |(end, _)| &text[..end])
}

fn pointer_phase_name(phase: InteractivePointerPhase) -> &'static str {
    match phase {
        InteractivePointerPhase::Began => "began",
        InteractivePointerPhase::Moved => "moved",
        InteractivePointerPhase::Ended => "ended",
        InteractivePointerPhase::Cancelled => "cancelled",
    }
}

fn private(value: impl std::fmt::Display) -> LogValue {
    LogValue::private(value)
}

/// One Session event with its context: the event is Trail's, the values are the device's.
pub(crate) fn debug_log(event: &'static str, fields: Vec<(&'static str, LogValue)>) {
    LOG.debug(event, &fields);
}

/// The accelerometer reading of a device held upright or on a side, as the Emulator's
/// `acceleration` sensor takes it (m/s², device axes: x right, y up). Upright reads +y; top turned
/// left, +x.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AndroidHeldGravity {
    x: f64,
    y: f64,
}

impl AndroidHeldGravity {
    pub const UPRIGHT: Self = Self { x: 0.0, y: 9.81 };

    /// Fails for a flat or unknown orientation: a device is held only upright or on a side.
    pub fn new(orientation: DevicePhysicalOrientation) -> TrailResult<Self> {
        Ok(Self::reported(Some(orientation.validated_held()?)))
    }

    /// The held reading for a reported orientation; flat or unknown reads as upright.
    pub fn reported(orientation: Option<DevicePhysicalOrientation>) -> Self {
        match orientation {
            Some(DevicePhysicalOrientation::PortraitUpsideDown) => Self { x: 0.0, y: -9.81 },
            Some(DevicePhysicalOrientation::LandscapeLeft) => Self { x: 9.81, y: 0.0 },
            Some(DevicePhysicalOrientation::LandscapeRight) => Self { x: -9.81, y: 0.0 },
            Some(
                DevicePhysicalOrientation::Portrait
                | DevicePhysicalOrientation::FaceUp
                | DevicePhysicalOrientation::FaceDown
                | DevicePhysicalOrientation::Unknown,
            )
            | None => Self::UPRIGHT,
        }
    }

    pub fn acceleration(&self) -> Vec<f32> {
        Self::vector(self.x, self.y)
    }

    /// Four swings across the held axis (the screen's horizontal as the device is held).
    pub fn shake_samples(&self) -> Vec<Vec<f32>> {
        let swing = 12.0;
        let across = |value: f64| if self.y != 0.0 { Self::vector(value, self.y) } else { Self::vector(self.x, value) };
        vec![across(swing), across(-swing), across(swing), across(-swing)]
    }

    fn vector(x: f64, y: f64) -> Vec<f32> {
        vec![x as f32, y as f32, 0.0]
    }
}

/// Signal streams merged into one "read again" signal.
pub struct AndroidChangeSignals;

impl AndroidChangeSignals {
    /// Yields on any of `streams`; ends when any of them ends (its source went away: the observer
    /// opens the merged signal again) or when the consumer stops.
    pub fn merged(streams: Vec<EventStream<()>>) -> EventStream<()> {
        let (sender, merged) = event_stream(Buffering::Newest(1));
        let relays: Vec<OwnedTask<()>> = streams
            .into_iter()
            .map(|mut stream| {
                let relayed = sender.clone();
                OwnedTask::spawn(async move {
                    while stream.next().await.is_some() {
                        relayed.send(());
                    }
                    relayed.finish();
                })
            })
            .collect();
        sender.on_termination(move |_| drop(relays));
        merged
    }
}

// Capabilities

impl Capabilities for AndroidEmulatorSessionConnection {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request
            .offer::<dyn DeviceSessionConnection>(|| self.clone())
            .offer::<dyn ApplicationConnection>(|| self.clone())
            .offer::<dyn ApplicationContextConnection>(|| self.clone())
            .offer::<dyn ScreenOutputConnection>(|| self.clone())
            .offer::<dyn DeviceFrameOutputConnection>(|| self.clone())
            .offer::<dyn PerceptionOutputConnection>(|| self.clone())
            .offer::<dyn InputConnection>(|| self.clone())
            .offer::<dyn trail_runtime::PagePanConnection>(|| self.clone())
            .offer::<dyn ScreenStreamOutputConnection>(|| self.clone())
            .offer::<dyn ScreenVideoConnection>(|| self.clone())
            .offer::<dyn VisualOutputConnection>(|| self.clone())
            .offer::<dyn AndroidRunnerAccessibilityToolsConnection>(|| self.clone())
            .offer::<dyn AndroidRunnerClipboardToolsConnection>(|| self.clone())
            .offer::<dyn AndroidRunnerRegionalToolsConnection>(|| self.clone())
            .offer::<dyn AndroidRunnerScreenReaderConnection>(|| self.clone())
            .offer::<dyn DeviceOrientationConnection>(|| self.clone())
            .offer::<dyn DeviceFoldConnection>(|| self.clone())
            .offer::<dyn DeviceFoldChangeObserving>(|| self.clone())
            .offer::<dyn ScreenContentChangeObserving>(|| self.clone())
            .offer::<dyn ScreenGeometryChangeObserving>(|| self.clone())
            .offer::<dyn RuntimePermissionChangeObserving>(|| self.clone())
            .offer::<dyn ApplicationInventoryChangeObserving>(|| self.clone())
            .offer::<dyn RegionalSettingsChangeObserving>(|| self.clone())
            .offer::<dyn SystemSettingsChangeObserving>(|| self.clone())
            .offer::<dyn DeviceLocationChangeObserving>(|| self.clone())
            .offer::<dyn DeviceScreenReaderSpeechChangeObserving>(|| self.clone())
            .offer::<dyn DeviceLockConnection>(|| self.clone())
            .offer::<dyn ProtectedScreenConnection>(|| self.clone())
            .offer::<dyn DeviceRestartInSessionConnection>(|| self.clone());
        self.offer_extension_capabilities(request);
    }
}

#[async_trait]
impl DeviceFrameOutputConnection for AndroidEmulatorSessionConnection {
    /// Resolve frame art from the AVD skin independently of the media pipeline. The geometry is
    /// read from the same authenticated Runner connection as the stream, so the frame response
    /// cannot claim a stale orientation/epoch after a device rotation.
    async fn resolve_device_frame(&self) -> TrailResult<Option<PlatformDeviceFrame>> {
        let _admission = self.admit_operation()?;
        // The shell is drawn with the interface unturned; the client turns the picture into it.
        let geometry = single_display::natural(&self.current_geometry().await?)?;
        Ok(self.device_frame_resolver.resolve_device_frame(&self.avd_name, &geometry).await)
    }
}

#[async_trait]
impl DeviceSessionConnection for AndroidEmulatorSessionConnection {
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

#[async_trait]
impl DeviceLockConnection for AndroidEmulatorSessionConnection {
    async fn device_lock_state(&self) -> DeviceLockState {
        match self.runner_phase() {
            AndroidSessionRunnerPhase::Locked => DeviceLockState::Locked,
            AndroidSessionRunnerPhase::Unlocking => DeviceLockState::Unlocking,
            // Not a lock: the restart says itself (`device_restarting` and the device's transition).
            AndroidSessionRunnerPhase::Ready(_)
            | AndroidSessionRunnerPhase::Failed(_)
            | AndroidSessionRunnerPhase::Rebooting => DeviceLockState::Unlocked,
        }
    }
}

#[async_trait]
impl ProtectedScreenConnection for AndroidEmulatorSessionConnection {
    async fn protected_screen(&self) -> TrailResult<Option<ProtectedScreen>> {
        self.read_protected_screen().await
    }

    /// The Emulator's own host composition (gRPC `streamScreenshot`, `getScreenshot`) draws
    /// `FLAG_SECURE` windows: the mirror shows the lock screen, so nothing stands in for it. An
    /// Android device (scrcpy, `screencap`) captures them black and answers false.
    fn capture_shows_protected_screens(&self) -> bool {
        true
    }
}

#[async_trait]
impl DeviceRestartInSessionConnection for AndroidEmulatorSessionConnection {
    async fn restart_in_session(&self) -> TrailResult<DeviceRestartResult> {
        self.restart_device_in_session().await
    }
}

#[async_trait]
impl ScreenOutputConnection for AndroidEmulatorSessionConnection {
    async fn screen_geometry(&self) -> TrailResult<ScreenGeometry> {
        self.read_screen_geometry().await
    }

    async fn capture_screenshot(&self) -> TrailResult<PlatformScreenshot> {
        self.take_screenshot().await
    }
}

#[async_trait]
impl PerceptionOutputConnection for AndroidEmulatorSessionConnection {
    async fn capture_perception(&self, request: &PerceptionRequest) -> TrailResult<PlatformPerceptionObservation> {
        self.capture_perception_observation(request).await
    }
}

#[async_trait]
impl trail_runtime::PagePanConnection for AndroidEmulatorSessionConnection {
    fn available(&self) -> bool {
        let Some(input) = &self.emulator_input else { return false };
        match input() {
            Ok(_) => true,
            Err(error) => {
                LOG.debug("emulator_pan_unavailable", &[("cause", private(error))]);
                false
            }
        }
    }

    async fn pan(&self, gesture: trail_runtime::ScrollGesture) -> TrailResult<()> {
        let _admission = self.admit_operation()?;
        self.require_unlocked("scroll")?;
        if self.state().pointer_gesture.is_some() {
            return Err(TrailError::new(
                TrailErrorCode::ClaimConflict,
                "An interactive pointer gesture is already active.",
            ));
        }
        self.locked_input_driver()?.pan(gesture).await
    }
}

#[async_trait]
impl InputConnection for AndroidEmulatorSessionConnection {
    /// The Runtime grounds an element query on the Perception snapshot the caller reads (the
    /// Runner's own tree), with the one rule every platform shares: free text names an identifier
    /// first, then the visible text, whole or as the agent projection cut it. The Runner then
    /// resolves the grounded identifier, label or text with its role and ordinal.
    fn element_grounding(&self) -> ElementGrounding {
        ElementGrounding::Runtime
    }

    async fn perform_input(&self, request: PlatformInputActionRequest) -> TrailResult<PlatformActionResult> {
        self.perform_input_request(request).await
    }

    async fn perform_interactive_pointer(&self, event: InteractivePointerEvent) -> TrailResult<()> {
        self.interactive_pointer(event).await
    }

    async fn perform_hardware_button(&self, button: HardwareButton, phase: HardwareButtonPhase) -> TrailResult<()> {
        self.hardware_button(button, phase).await
    }
}

#[async_trait]
impl ScreenStreamOutputConnection for AndroidEmulatorSessionConnection {
    async fn open_screen_stream(&self) -> TrailResult<Arc<dyn PlatformScreenStreamSubscription>> {
        self.screen_stream().await
    }
}

/// The video is the mirror's own H.264 (the Emulator's frames, encoded once, upright) written into
/// MP4 and, when asked, the sound of the Emulator's own gRPC `streamAudio`. No second capture, no
/// Android version limit, and the device keeps playing.
#[async_trait]
impl ScreenVideoConnection for AndroidEmulatorSessionConnection {
    async fn start_screen_video(
        &self,
        request: ScreenVideoRequest,
    ) -> TrailResult<Arc<dyn PlatformScreenVideoRecording>> {
        let _admission = self.admit_operation()?;
        let Some(stream_hub) = self.stream_hub.clone() else { return Err(Self::stream_capability_unavailable()) };
        let geometry = self.current_geometry().await?;
        let subscription = AndroidScreenVideoRecording::open_subscription(stream_hub.as_ref(), geometry)?;
        let source = if request.sound && self.sounds.records_sound() { self.audio_source() } else { None };
        if let Some(source) = &source {
            source.begin();
        }
        let detach = source
            .clone()
            .map(|source| -> ScreenVideoDetach { Box::new(move || async move { source.stop().await }.boxed()) });
        let sounds = self.sounds.clone();
        let recorder =
            AndroidScreenVideoRecording::start_recorder(request, subscription, self.clock.clone(), sounds, detach)
                .await?;
        if let Some(sound) = recorder.sound() {
            match source {
                Some(source) => source.attach(sound),
                // Asked for, and the Session has nothing to take it from. A video that continues
                // keeps the sound it already has.
                None => sound.mark_interrupted(),
            }
        }
        Ok(recorder)
    }
}

#[async_trait]
impl VisualOutputConnection for AndroidEmulatorSessionConnection {
    async fn open_visual_observation(&self) -> TrailResult<Box<dyn PlatformVisualObservationSubscription>> {
        self.visual_observation().await
    }
}

#[async_trait]
impl AndroidRunnerAccessibilityToolsConnection for AndroidEmulatorSessionConnection {
    async fn supports_accessibility_tools(&self) -> TrailResult<bool> {
        self.accessibility_tools_supported().await
    }

    async fn capture_accessibility_tree(
        &self,
        maximum_node_count: i64,
        maximum_depth: i64,
    ) -> TrailResult<AndroidRunnerAccessibilitySnapshot> {
        self.accessibility_tree(maximum_node_count, maximum_depth).await
    }

    async fn hit_test_accessibility(
        &self,
        point: NormalizedPoint,
        maximum_node_count: i64,
        maximum_depth: i64,
    ) -> TrailResult<AndroidRunnerAccessibilityHitTest> {
        self.accessibility_hit_test(point, maximum_node_count, maximum_depth).await
    }
}

#[async_trait]
impl AndroidRunnerClipboardToolsConnection for AndroidEmulatorSessionConnection {
    async fn supports_clipboard_tools(&self) -> TrailResult<bool> {
        self.clipboard_tools_supported(false).await
    }

    async fn supports_clipboard_write(&self) -> TrailResult<bool> {
        self.clipboard_tools_supported(true).await
    }

    async fn read_clipboard(&self) -> TrailResult<String> {
        let _admission = self.admit_operation()?;
        self.runner_tool::<dyn AndroidRunnerClipboardToolsConnection>("clipboard")?.read_clipboard().await
    }

    async fn write_clipboard(&self, text: String) -> TrailResult<usize> {
        let _admission = self.admit_operation()?;
        self.runner_tool::<dyn AndroidRunnerClipboardToolsConnection>("clipboard")?.write_clipboard(text).await
    }
}

#[async_trait]
impl AndroidRunnerRegionalToolsConnection for AndroidEmulatorSessionConnection {
    async fn supports_regional_tools(&self) -> TrailResult<bool> {
        self.regional_tools_supported().await
    }

    async fn read_locales(&self) -> TrailResult<Vec<String>> {
        let _admission = self.admit_operation()?;
        self.runner_tool::<dyn AndroidRunnerRegionalToolsConnection>("regional")?.read_locales().await
    }

    async fn write_locales(&self, languages: Vec<String>) -> TrailResult<Vec<String>> {
        let _admission = self.admit_operation()?;
        self.runner_tool::<dyn AndroidRunnerRegionalToolsConnection>("regional")?.write_locales(languages).await
    }

    async fn read_supported_regional(&self) -> TrailResult<AndroidRunnerRegionalSupported> {
        let _admission = self.admit_operation()?;
        self.runner_tool::<dyn AndroidRunnerRegionalToolsConnection>("regional")?.read_supported_regional().await
    }
}

#[async_trait]
impl AndroidRunnerScreenReaderConnection for AndroidEmulatorSessionConnection {
    async fn screen_reader_events(&self, since: Option<u64>) -> TrailResult<AndroidRunnerScreenReaderEvents> {
        let _admission = self.admit_operation()?;
        self.runner_tool::<dyn AndroidRunnerScreenReaderConnection>("screenReader")?.screen_reader_events(since).await
    }

    async fn focus_screen_reader(&self, point: NormalizedPoint) -> TrailResult<bool> {
        let _admission = self.admit_operation()?;
        self.runner_tool::<dyn AndroidRunnerScreenReaderConnection>("screenReader")?.focus_screen_reader(point).await
    }
}

#[async_trait]
impl DeviceOrientationConnection for AndroidEmulatorSessionConnection {
    async fn set_device_orientation(&self, orientation: DevicePhysicalOrientation) -> TrailResult<()> {
        self.hold_orientation(orientation).await
    }
}

/// The fold is read and moved on the host (the Emulator's model) with the lit panel read from the
/// guest; no Runner is involved, so a locked device folds too.
#[async_trait]
impl DeviceFoldConnection for AndroidEmulatorSessionConnection {
    async fn fold_state(&self) -> TrailResult<DeviceFoldState> {
        let _admission = self.admit_operation()?;
        self.require_fold()?.state().await
    }

    async fn change_fold(&self, request: DeviceFoldChangeRequest) -> TrailResult<DeviceFoldState> {
        let _admission = self.admit_operation()?;
        self.require_fold()?.change(request).await
    }

    async fn drive_fold(&self, drive: DeviceFoldDrive) -> TrailResult<()> {
        let _admission = self.admit_operation()?;
        self.require_fold()?.drive(drive).await
    }
}

#[async_trait]
impl ScreenContentChangeObserving for AndroidEmulatorSessionConnection {
    /// The Runner's accessibility-event push (`runner.ui.changed`). Long-lived, so it is not an
    /// admitted operation; it ends with this Runner generation (a reboot, or a lock that replaces
    /// the Runner), and the observer opens it again.
    async fn screen_content_changes(&self) -> TrailResult<EventStream<()>> {
        self.runner_pushes(AndroidRunnerPush::UiChanged, "screen changes").await
    }
}

#[async_trait]
impl ScreenGeometryChangeObserving for AndroidEmulatorSessionConnection {
    /// The Runner's screen change push (a turn, from Trail, the Emulator's window or the guest's
    /// auto-rotate, relayouts every window, which raises the accessibility events it forwards)
    /// and, on a foldable, the fold controller's posture signal (the inner or outer panel). Ends
    /// with the Runner's push (this Runner generation), so the observer opens it again.
    async fn screen_geometry_changes(&self) -> TrailResult<EventStream<()>> {
        let screen = self.screen_content_changes().await?;
        let Some(fold) = &self.fold else { return Ok(screen) };
        match fold.changes() {
            Ok(posture) => Ok(AndroidChangeSignals::merged(vec![screen, posture])),
            Err(error) => {
                // The Runner push still signals the turn; only a posture change waits for the
                // safety read.
                DISPLAY.debug("android_screen_geometry_fold_signal_unavailable", &[("error", LogValue::error(&error))]);
                Ok(screen)
            }
        }
    }
}

#[async_trait]
impl RuntimePermissionChangeObserving for AndroidEmulatorSessionConnection {
    /// The Runner's `PackageManager` permission listener push (`runner.permissions.changed`); it
    /// ends with this Runner generation and the observer opens it again.
    async fn runtime_permission_changes(&self) -> TrailResult<EventStream<()>> {
        self.runner_pushes(AndroidRunnerPush::PermissionsChanged, "permission changes").await
    }
}

#[async_trait]
impl ApplicationInventoryChangeObserving for AndroidEmulatorSessionConnection {
    /// The Runner's package broadcast push (`runner.packages.changed`); it ends with this Runner
    /// generation and the observer opens it again.
    async fn application_inventory_changes(&self) -> TrailResult<EventStream<()>> {
        self.runner_pushes(AndroidRunnerPush::PackagesChanged, "application changes").await
    }
}

#[async_trait]
impl RegionalSettingsChangeObserving for AndroidEmulatorSessionConnection {
    /// The Runner's locale, time zone and time broadcast push (`runner.regional.changed`); it ends
    /// with this Runner generation and the observer opens it again.
    async fn regional_settings_changes(&self) -> TrailResult<EventStream<()>> {
        self.runner_pushes(AndroidRunnerPush::RegionalChanged, "regional changes").await
    }
}

#[async_trait]
impl SystemSettingsChangeObserving for AndroidEmulatorSessionConnection {
    /// The Runner's accessibility, display and screen reader settings push
    /// (`runner.settings.changed`); it ends with this Runner generation and the observer opens it
    /// again. A Runner without it fails the subscribe: the topics keep their safety read.
    async fn system_settings_changes(&self) -> TrailResult<EventStream<()>> {
        self.runner_pushes(AndroidRunnerPush::SettingsChanged, "settings changes").await
    }
}

#[async_trait]
impl DeviceLocationChangeObserving for AndroidEmulatorSessionConnection {
    /// The Runner's GPS fix push (`runner.location.changed`): Extended Controls, `adb emu geo fix`
    /// or a route moved the fix. The Emulator's gRPC has no GPS stream.
    async fn device_location_changes(&self) -> TrailResult<EventStream<()>> {
        self.runner_pushes_or_ready(AndroidRunnerPush::LocationChanged, "location changes").await
    }
}

#[async_trait]
impl DeviceScreenReaderSpeechChangeObserving for AndroidEmulatorSessionConnection {
    /// The Runner's speech journal push (`runner.screen-reader.changed`): TalkBack spoke, an app
    /// announced, a live region or the reader's focus moved. Ends with the Runner generation;
    /// while the Runner is down, ends when it is back.
    async fn screen_reader_speech_changes(&self) -> TrailResult<EventStream<()>> {
        self.runner_pushes_or_ready(AndroidRunnerPush::ScreenReaderChanged, "screen reader speech").await
    }
}

#[async_trait]
impl DeviceFoldChangeObserving for AndroidEmulatorSessionConnection {
    async fn fold_changes(&self) -> TrailResult<EventStream<()>> {
        self.fold_change_signals().await
    }
}

#[async_trait]
impl ApplicationConnection for AndroidEmulatorSessionConnection {
    async fn list_installed_applications(&self) -> TrailResult<Vec<InstalledApplication>> {
        let _admission = self.admit_operation()?;
        self.application_provider.list_installed_applications().await
    }

    async fn application_icon(&self, application_id: &str) -> TrailResult<ApplicationIcon> {
        let _admission = self.admit_operation()?;
        self.application_provider.application_icon(application_id).await
    }

    async fn install_application(&self, bundle: &Path) -> TrailResult<Option<String>> {
        let _admission = self.admit_operation()?;
        self.application_provider.install_application(bundle).await
    }

    async fn uninstall_application(&self, application_id: &str) -> TrailResult<()> {
        let _admission = self.admit_operation()?;
        self.application_provider.uninstall_application(application_id).await
    }

    async fn launch_application(&self, application_id: &str, options: ApplicationLaunchOptions) -> TrailResult<()> {
        let _admission = self.admit_operation()?;
        self.require_unlocked("launchApplication")?;
        self.application_provider.launch_application(application_id, &options).await
    }

    async fn activate_application(&self, application_id: &str) -> TrailResult<()> {
        let _admission = self.admit_operation()?;
        self.require_unlocked("activateApplication")?;
        self.application_provider.activate_application(application_id).await
    }

    async fn terminate_application(&self, application_id: &str) -> TrailResult<()> {
        let _admission = self.admit_operation()?;
        self.application_provider.terminate_application(application_id).await
    }

    async fn reset_application(&self, application_id: &str) -> TrailResult<()> {
        let _admission = self.admit_operation()?;
        self.require_unlocked("resetApplication")?;
        self.application_provider.reset_application(application_id).await
    }

    async fn application_details(
        &self,
        application_id: &str,
        include_data_size: bool,
    ) -> TrailResult<ApplicationDetails> {
        let _admission = self.admit_operation()?;
        self.application_provider.application_details(application_id, include_data_size).await
    }

    async fn clear_application_data(&self, application_id: &str) -> TrailResult<()> {
        let _admission = self.admit_operation()?;
        self.application_provider.clear_application_data(application_id).await
    }

    async fn export_application(&self, application_id: &str, directory: &Path) -> TrailResult<Vec<PathBuf>> {
        let _admission = self.admit_operation()?;
        self.application_provider.export_application(application_id, directory).await
    }

    async fn perform_notification(
        &self,
        operation: &trail_application::NotificationOperation,
    ) -> TrailResult<Option<bool>> {
        let _admission = self.admit_operation()?;
        self.require_unlocked("notifications")?;
        self.application_provider.perform_notification(operation).await
    }

    async fn open_application_url(&self, url: &str) -> TrailResult<()> {
        let _admission = self.admit_operation()?;
        self.require_unlocked("openURL")?;
        self.application_provider.open_url(url).await
    }
}

#[async_trait]
impl ApplicationContextConnection for AndroidEmulatorSessionConnection {
    async fn observe_application_context(&self) -> TrailResult<ApplicationContextObservationStream> {
        let _admission = self.admit_operation()?;
        self.application_context_provider.observe()
    }

    async fn reconcile_application_context(&self) -> TrailResult<ApplicationContextObservation> {
        let _admission = self.admit_operation()?;
        self.application_context_provider.reconcile().await
    }
}
