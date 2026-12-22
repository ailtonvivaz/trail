//! The host authority for an Android foldable Emulator: the fold through the Emulator's physical
//! model, the lit panel from the guest.

use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use trail_android::command::{AndroidCommand, CommandRunner, SharedCommandRunner};
use trail_android::log::FOLD as LOG;
use trail_android_control::{AndroidEmulatorFoldControlling, AndroidEmulatorRotation};
use trail_base::{
    Buffering, EventStream, OnDrop, OwnedTask, SharedClock, TrailError, TrailErrorCode, TrailErrorDetail, TrailResult,
    event_stream,
};
use trail_device::{
    DeviceFoldChangeRequest, DeviceFoldChangeSubscribers, DeviceFoldDrive, DeviceFoldState, DeviceFoldTarget,
    DevicePose, HeldOrientation,
};
use trail_logging::LogValue;
use trail_runtime::{DevicePhysicalOrientation, ScreenDisplay, ScreenGeometry, ScreenPixelSize};

use super::android_fold_displays::{
    AndroidCommittedDeviceState, AndroidDisplaySnapshot, AndroidEmulatorOrientation, AndroidFoldHingeRanges,
    AndroidFoldPanel, AndroidFoldPanelLayout,
};
use crate::command_failure::command_failure;

/// One read of the guest's fold-relevant state: the panels and the lit one (`dumpsys display`) and
/// the committed device state (`cmd device_state state`).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidFoldGuestReading {
    pub snapshot: AndroidDisplaySnapshot,
    pub committed_state: Option<AndroidCommittedDeviceState>,
}

/// Reads the guest's fold state. Injectable so the fold orchestration is testable without a guest.
#[async_trait]
pub trait AndroidFoldGuestReader: Send + Sync {
    async fn read(&self) -> TrailResult<AndroidFoldGuestReading>;
}

/// Both guest reads in one ADB shell round trip.
pub struct AndroidADBFoldGuestReader {
    pub adb_path: PathBuf,
    pub serial: String,
    pub command_executor: SharedCommandRunner,
    pub timeout_nanoseconds: u64,
}

impl AndroidADBFoldGuestReader {
    pub const SEPARATOR: &'static str = "__TRAIL_FOLD_DUMPSYS_DISPLAY__";
    pub const SHELL_SCRIPT: &'static str =
        "cmd device_state state; echo __TRAIL_FOLD_DUMPSYS_DISPLAY__; dumpsys display";

    pub fn reading(output: &str) -> AndroidFoldGuestReading {
        let parts: Vec<&str> = output.split(Self::SEPARATOR).collect();
        let (state_output, display_output) = if parts.len() > 1 { (parts[0], parts[1]) } else { ("", output) };
        AndroidFoldGuestReading {
            snapshot: AndroidDisplaySnapshot::parse(display_output),
            committed_state: AndroidCommittedDeviceState::parse(state_output),
        }
    }
}

#[async_trait]
impl AndroidFoldGuestReader for AndroidADBFoldGuestReader {
    async fn read(&self) -> TrailResult<AndroidFoldGuestReading> {
        let mut command =
            AndroidCommand::new(&self.adb_path, ["-s", self.serial.as_str(), "shell", Self::SHELL_SCRIPT]);
        command.output_limit_bytes = 4 * 1_024 * 1_024;
        let result = self
            .command_executor
            .run(command, Duration::from_nanos(self.timeout_nanoseconds))
            .await
            .map_err(|error| command_failure(&error, "android-fold-guest-read"))?;
        if !result.termination.succeeded() {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The Android Emulator did not answer the fold state read over ADB.",
            )
            .retryable(true)
            .detail("operation", "android-fold-guest-read")
            .detail("termination", format!("{:?}", result.termination)));
        }
        Ok(Self::reading(&result.standard_output))
    }
}

/// Finds whether a Session's device is a real two-panel foldable: one guest read at Session setup.
pub struct AndroidFoldLayoutProbe;

impl AndroidFoldLayoutProbe {
    pub async fn probe(guest: &dyn AndroidFoldGuestReader, serial: &str) -> Option<AndroidFoldPanelLayout> {
        match guest.read().await {
            Ok(reading) => {
                let layout = AndroidFoldPanelLayout::from_snapshot(&reading.snapshot);
                debug_log(
                    "android_fold_layout_probed",
                    vec![
                        ("serial", private(serial)),
                        ("builtInPanels", private(reading.snapshot.built_in_panels.len())),
                        ("foldable", private(layout.is_some())),
                    ],
                );
                layout
            }
            Err(error) => {
                // Best effort: the Session works without the fold; fold calls then say why.
                debug_log(
                    "android_fold_layout_probe_failed",
                    vec![("serial", private(serial)), ("causeType", LogValue::error_type(&error))],
                );
                None
            }
        }
    }
}

/// Whether the guest's lit panel agrees with the Emulator's hinge. A guest told to take another
/// device state (`cmd device_state state N`, an app asking for rear display mode) lights a panel
/// the hinge does not explain; the Emulator's own capture (gRPC, console) then composes the panel
/// at the wrong size, so it is not trusted.
#[derive(Debug, Clone, PartialEq)]
pub enum AndroidFoldConsistency {
    Consistent,
    Diverged(AndroidFoldDivergence),
}

#[derive(Debug, Clone, PartialEq)]
pub struct AndroidFoldDivergence {
    pub hinge_angle_degrees: f64,
    pub expected_panel: AndroidFoldPanel,
    pub lit_panel: AndroidFoldPanel,
    pub committed_state: Option<AndroidCommittedDeviceState>,
}

impl AndroidFoldDivergence {
    pub fn details(&self) -> Vec<TrailErrorDetail> {
        vec![
            TrailErrorDetail::new("reason", "guest_device_state_diverged"),
            TrailErrorDetail::new("hingeAngleDegrees", format!("{:?}", self.hinge_angle_degrees)),
            TrailErrorDetail::new("expectedPanel", self.expected_panel.as_str()),
            TrailErrorDetail::new("litPanel", self.lit_panel.as_str()),
            TrailErrorDetail::new(
                "committedState",
                self.committed_state.as_ref().map_or("unknown", |state| state.name.as_str()),
            ),
        ]
    }
}

/// How the controller paces itself.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AndroidHostFoldTiming {
    /// After the hinge reached its target, the guest must light the expected panel this soon.
    pub panel_settle_timeout_nanoseconds: u64,
    /// Guest reads cost an ADB round trip; poll at this pace.
    pub poll_nanoseconds: u64,
    /// The Emulator takes a value per frame of a 60 Hz sweep.
    pub sweep_frame_nanoseconds: u64,
    /// The model reads back as set; anything farther moved under us.
    pub hinge_reach_tolerance_degrees: f64,
    /// A lit panel the hinge does not explain must persist this long to be a divergence, not the
    /// guest still switching.
    pub divergence_confirm_seconds: f64,
}

impl Default for AndroidHostFoldTiming {
    fn default() -> Self {
        Self {
            panel_settle_timeout_nanoseconds: 8_000_000_000,
            poll_nanoseconds: 150_000_000,
            sweep_frame_nanoseconds: 16_666_667,
            hinge_reach_tolerance_degrees: 0.5,
            divergence_confirm_seconds: 1.5,
        }
    }
}

/// Opens the Emulator's physical model; the Session's own gRPC connection.
pub type AndroidFoldControlFactory =
    Arc<dyn Fn() -> TrailResult<Arc<dyn AndroidEmulatorFoldControlling>> + Send + Sync>;

struct State {
    control: Option<Arc<dyn AndroidEmulatorFoldControlling>>,
    /// A factory failure is permanent for the generation (no token: not started by Trail).
    control_failure: Option<TrailError>,
    is_closed: bool,
    /// Bumped by every change this Session makes; a cached display older than it is re-read.
    epoch: u64,
    cached_display: Option<(u64, ScreenPixelSize, ScreenDisplay)>,
    consistency: AndroidFoldConsistency,
    /// When the current mismatch between hinge and lit panel was first seen, in clock seconds.
    mismatch_since: Option<f64>,
    /// Open `changes()` streams, told about every change this Session makes.
    change_subscribers: DeviceFoldChangeSubscribers,
}

/// The host authority for an Android foldable Emulator (Pixel Fold family) in one Session
/// generation: the fold itself through the Emulator's physical model (one persistent gRPC
/// connection, opened on first use and closed with the Session), and the lit panel from the guest.
///
/// The Emulator's model is exact and immediate (the hinge and rotation read back as set); the guest
/// decides which panel is lit, with hysteresis. A change sweeps the hinge host-side (ease-out,
/// 60 Hz), holds the pose's orientation through the model rotation, and waits, bounded, for the
/// guest to light the expected panel. Same contract as the iOS host fold controller.
pub struct AndroidHostFoldController {
    layout: AndroidFoldPanelLayout,
    ranges: AndroidFoldHingeRanges,
    guest: Arc<dyn AndroidFoldGuestReader>,
    make_control: AndroidFoldControlFactory,
    timing: AndroidHostFoldTiming,
    clock: SharedClock,
    serial: String,
    state: Mutex<State>,
}

impl AndroidHostFoldController {
    pub fn new(
        layout: AndroidFoldPanelLayout,
        serial: impl Into<String>,
        guest: Arc<dyn AndroidFoldGuestReader>,
        control: AndroidFoldControlFactory,
        clock: SharedClock,
    ) -> Self {
        Self::with(
            layout,
            serial,
            guest,
            control,
            AndroidFoldHingeRanges::default(),
            AndroidHostFoldTiming::default(),
            clock,
        )
    }

    pub fn with(
        layout: AndroidFoldPanelLayout,
        serial: impl Into<String>,
        guest: Arc<dyn AndroidFoldGuestReader>,
        control: AndroidFoldControlFactory,
        ranges: AndroidFoldHingeRanges,
        timing: AndroidHostFoldTiming,
        clock: SharedClock,
    ) -> Self {
        Self {
            layout,
            ranges,
            guest,
            make_control: control,
            timing,
            clock,
            serial: serial.into(),
            state: Mutex::new(State {
                control: None,
                control_failure: None,
                is_closed: false,
                epoch: 0,
                cached_display: None,
                consistency: AndroidFoldConsistency::Consistent,
                mismatch_since: None,
                change_subscribers: DeviceFoldChangeSubscribers::new(),
            }),
        }
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        // Every critical section leaves the state whole, so a panic elsewhere cannot corrupt it.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The Emulator's own capture can be trusted for the lit panel.
    pub fn is_host_capture_trusted(&self) -> bool {
        !matches!(self.lock().consistency, AndroidFoldConsistency::Diverged(_))
    }

    pub fn consistency(&self) -> AndroidFoldConsistency {
        self.lock().consistency.clone()
    }

    // Fold

    pub async fn state(&self) -> TrailResult<DeviceFoldState> {
        let control = self.require_control()?;
        let angle = control.hinge_angle().await?;
        let orientation = Self::physical_orientation(control.as_ref()).await?;
        let mut reading = self.guest.read().await?;
        let mut panel = self.lit_panel(&reading)?;
        // A mismatch right after a change elsewhere is the guest still switching: look again until
        // it agrees or the mismatch has lasted long enough to be a divergence.
        while self.evaluate(angle, panel, &reading) && !self.is_diverged() {
            self.sleep(self.timing.poll_nanoseconds).await;
            reading = self.guest.read().await?;
            panel = self.lit_panel(&reading)?;
        }
        self.fold_state(panel, angle, orientation)
    }

    pub async fn change(&self, request: DeviceFoldChangeRequest) -> TrailResult<DeviceFoldState> {
        let control = self.require_control()?;
        if let DeviceFoldTarget::Pose(pose) = request.target
            && !self.ranges.reaches(pose)
        {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                format!(
                    "This Android foldable cannot hold the {} pose: it lights the inner panel from about 35° to 180°, so no half-open pose shows the cover.",
                    pose.as_str()
                ),
            )
            .detail("capability", "fold")
            .detail("pose", pose.as_str())
            .detail("reason", "pose_unreachable"));
        }
        // Moving the hinge cannot move a guest held in another device state: say so instead of
        // timing out on a panel that will never light.
        let start_angle = control.hinge_angle().await?;
        let before = self.guest.read().await?;
        let before_panel = self.lit_panel(&before)?;
        if self.evaluate(start_angle, before_panel, &before)
            && let AndroidFoldConsistency::Diverged(divergence) = self.consistency()
        {
            let mut error = TrailError::new(
                TrailErrorCode::DeviceNotReady,
                "The Android guest lights a panel its hinge does not explain (a device state set inside the guest). Reset it (`adb shell cmd device_state state reset`) to fold.",
            );
            error.details = divergence.details();
            return Err(error);
        }
        self.lock().epoch += 1;
        // The hinge may have moved even when the change fails or its caller goes away: observers
        // read it again.
        let _after = OnDrop::new(|| {
            let mut state = self.lock();
            state.epoch += 1;
            state.change_subscribers.signal();
        });
        let target = request.target.angle_degrees();
        self.sweep_hinge(control.as_ref(), start_angle, target, request.sweep_milliseconds).await?;
        let reached = control.hinge_angle().await?;
        if (reached - target).abs() > self.timing.hinge_reach_tolerance_degrees {
            return Err(TrailError::new(
                TrailErrorCode::Timeout,
                "The foldable's hinge did not reach the requested angle in time.",
            )
            .retryable(true)
            .detail("targetDegrees", format!("{target:?}"))
            .detail("readingDegrees", format!("{reached:?}")));
        }
        let expected = request
            .target
            .expected_posture()
            .map(AndroidFoldPanel::from_posture)
            .or_else(|| self.ranges.expected_panel(target));
        let panel = self.wait_for_panel(expected).await?;
        if let Some(orientation) = request.orientation {
            Self::set_rotation(control.as_ref(), orientation).await?;
        }
        let held = Self::physical_orientation(control.as_ref()).await?;
        self.fold_state(panel, reached, held)
    }

    /// Applies a continuous drive at once, without waiting for the guest to light a panel.
    pub async fn drive(&self, drive: DeviceFoldDrive) -> TrailResult<()> {
        let control = self.require_control()?;
        match drive {
            DeviceFoldDrive::Hinge { degrees } => control.set_hinge_angle(degrees).await?,
        }
        self.changed();
        Ok(())
    }

    /// Turns the device through the model rotation (the same one a pose holds), so the
    /// accelerometer and the orientation read back agree.
    pub async fn set_orientation(&self, orientation: DevicePhysicalOrientation) -> TrailResult<()> {
        let control = self.require_control()?;
        Self::set_rotation(control.as_ref(), orientation.validated_held()?).await?;
        self.changed();
        Ok(())
    }

    /// The Emulator's model can be driven (a Trail-started Emulator, token present). Without it the
    /// device still turns through the accelerometer; only the fold needs the model.
    pub fn can_drive_model(&self) -> bool {
        self.optional_control().is_some()
    }

    fn changed(&self) {
        let mut state = self.lock();
        state.epoch += 1;
        state.change_subscribers.signal();
    }

    // Change signal

    /// "The fold may have changed", for observers that re-read `state()` on a signal: every posture
    /// change the Emulator's model notifies (gRPC `streamNotification`, changes made outside Trail
    /// included) and every change this Session makes. The Emulator notifies the posture, not the
    /// hinge angle or the rotation, so a hinge moved outside Trail within one posture range, or a
    /// rotation from the Emulator's window, is only seen by the observer's safety read. The
    /// guest's lit panel lags the hinge; `state()` already waits for it. Ends with `close()`. Fails
    /// like the fold when the model cannot be driven.
    pub fn changes(&self) -> TrailResult<EventStream<()>> {
        let control = self.require_control()?;
        let mut session_changes = self.lock().change_subscribers.add();
        let mut postures = control.posture_changes();
        let serial = self.serial.clone();
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let relayed = sender.clone();
        let relay = OwnedTask::spawn(async move {
            // The current posture arrives first, on subscription: not a change.
            let mut is_first = true;
            let mut postures_open = true;
            loop {
                tokio::select! {
                    change = session_changes.next() => {
                        if change.is_none() {
                            relayed.finish();
                            return;
                        }
                        relayed.send(());
                    }
                    posture = postures.next(), if postures_open => match posture {
                        Ok(Some(_)) if is_first => is_first = false,
                        Ok(Some(_)) => {
                            relayed.send(());
                        }
                        Ok(None) => {
                            debug_log("android_fold_posture_stream_ended", vec![("serial", private(&serial))]);
                            postures_open = false;
                        }
                        Err(error) => {
                            // The Session's own changes still signal; the rest waits for the safety read.
                            debug_log(
                                "android_fold_posture_stream_failed",
                                vec![("serial", private(&serial)), ("causeType", LogValue::error_type(&error))],
                            );
                            postures_open = false;
                        }
                    },
                }
            }
        });
        sender.on_termination(move |_| drop(relay));
        Ok(stream)
    }

    // Geometry

    /// Adds the lit panel's display and the model's physical orientation to a geometry measured on
    /// logical display 0. The display is cached per upright size: a fold or a quarter turn changes
    /// the size; a change this Session makes invalidates it. A miss costs one guest read.
    pub async fn decorate(&self, geometry: ScreenGeometry) -> TrailResult<ScreenGeometry> {
        if self.lock().is_closed {
            return Err(Self::shutting_down());
        }
        let Some(pixel_size) = geometry.pixel_size else { return Ok(geometry) };
        let orientation = self.host_orientation().await.or(geometry.device_physical_orientation);
        let cached = {
            let state = self.lock();
            state.cached_display.filter(|(epoch, size, _)| *epoch == state.epoch && *size == pixel_size)
        };
        if let Some((_, _, display)) = cached {
            match Self::geometry(&geometry, display, orientation) {
                Ok(decorated) => return Ok(decorated),
                // Same size, other shape (a panel swap to an equal size): read the guest again.
                Err(error) => debug_log(
                    "android_fold_cached_display_rejected",
                    vec![("serial", private(&self.serial)), ("cause", private(&error))],
                ),
            }
        }
        let mut last_error: Option<TrailError> = None;
        for attempt in 0..2 {
            let reading = self.guest.read().await?;
            let panel = self.lit_panel(&reading)?;
            let Some(rotation) = reading.snapshot.default_display.map(|display| display.rotation) else {
                last_error = Some(Self::lit_panel_unresolved(&reading, "default_display_rotation_missing"));
                continue;
            };
            let display = self.layout.display(panel, rotation)?;
            if let Some(angle) = self.host_hinge_angle().await {
                self.evaluate(angle, panel, &reading);
            }
            match Self::geometry(&geometry, display, orientation) {
                Ok(decorated) => {
                    let mut state = self.lock();
                    state.cached_display = Some((state.epoch, pixel_size, display));
                    return Ok(decorated);
                }
                Err(error) => {
                    // The guest swapped panels or turned between the geometry read and this one.
                    debug_log(
                        "android_fold_display_mismatch",
                        vec![
                            ("serial", private(&self.serial)),
                            ("attempt", private(attempt)),
                            ("pixelSize", private(format_args!("{}x{}", pixel_size.width, pixel_size.height))),
                            ("panel", private(panel.as_str())),
                            ("rotation", private(rotation)),
                        ],
                    );
                    last_error = Some(error);
                }
            }
        }
        Err(TrailError::new(
            TrailErrorCode::DeviceNotReady,
            "The Android foldable's lit panel is changing; read the screen again.",
        )
        .retryable(true)
        .detail("capability", "fold")
        .detail("reason", "lit_panel_changing")
        .detail("cause", last_error.map_or_else(|| "unknown".to_owned(), |error| error.to_string())))
    }

    /// Stops using the Emulator model. The connection belongs to the Session, which closes it.
    pub async fn close(&self) {
        let mut state = self.lock();
        if state.is_closed {
            return;
        }
        state.is_closed = true;
        state.control = None;
        state.change_subscribers.finish_all();
    }

    // Internals

    fn is_diverged(&self) -> bool {
        matches!(self.lock().consistency, AndroidFoldConsistency::Diverged(_))
    }

    fn shutting_down() -> TrailError {
        TrailError::new(TrailErrorCode::RunnerUnavailable, "The Android Emulator Session is shutting down.")
    }

    fn require_control(&self) -> TrailResult<Arc<dyn AndroidEmulatorFoldControlling>> {
        {
            let state = self.lock();
            if state.is_closed {
                return Err(Self::shutting_down());
            }
            if let Some(control) = &state.control {
                return Ok(control.clone());
            }
            if let Some(failure) = &state.control_failure {
                return Err(failure.clone());
            }
        }
        // Opened outside the lock: the factory may open a connection.
        match (self.make_control)() {
            Ok(made) => {
                let mut state = self.lock();
                if state.is_closed {
                    return Err(Self::shutting_down());
                }
                Ok(state.control.get_or_insert(made).clone())
            }
            Err(error) => {
                self.lock().control_failure = Some(error.clone());
                Err(error)
            }
        }
    }

    /// The control when it can be had, else `None` (debug-logged once per cause): geometry works
    /// without the model, only the fold needs it.
    fn optional_control(&self) -> Option<Arc<dyn AndroidEmulatorFoldControlling>> {
        let had_failure = self.lock().control_failure.is_some();
        match self.require_control() {
            Ok(control) => Some(control),
            Err(error) => {
                if !had_failure {
                    debug_log(
                        "android_fold_control_unavailable",
                        vec![("serial", private(&self.serial)), ("cause", private(&error))],
                    );
                }
                None
            }
        }
    }

    async fn host_orientation(&self) -> Option<DevicePhysicalOrientation> {
        let control = self.optional_control()?;
        match Self::physical_orientation(control.as_ref()).await {
            Ok(orientation) => orientation,
            Err(error) => {
                debug_log(
                    "android_fold_rotation_read_failed",
                    vec![("serial", private(&self.serial)), ("causeType", LogValue::error_type(&error))],
                );
                None
            }
        }
    }

    async fn host_hinge_angle(&self) -> Option<f64> {
        let control = self.optional_control()?;
        match control.hinge_angle().await {
            Ok(angle) => Some(angle),
            Err(error) => {
                debug_log(
                    "android_fold_hinge_read_failed",
                    vec![("serial", private(&self.serial)), ("causeType", LogValue::error_type(&error))],
                );
                None
            }
        }
    }

    async fn physical_orientation(
        control: &dyn AndroidEmulatorFoldControlling,
    ) -> TrailResult<Option<DevicePhysicalOrientation>> {
        let rotation = control.rotation().await?;
        Ok(DevicePhysicalOrientation::android_emulator(rotation.x, rotation.y, rotation.z))
    }

    async fn set_rotation(
        control: &dyn AndroidEmulatorFoldControlling,
        orientation: DevicePhysicalOrientation,
    ) -> TrailResult<()> {
        let Some(z) = orientation.android_emulator_z_degrees() else {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The Android Emulator rotation cannot hold this orientation.",
            )
            .detail("orientation", orientation.as_str()));
        };
        control.set_rotation(AndroidEmulatorRotation { x: 0.0, y: 0.0, z }).await
    }

    /// Seconds on the clock, the unit the timing's durations are in.
    fn now(&self) -> f64 {
        self.clock.now() as f64 / 1_000_000_000.0
    }

    async fn sleep(&self, nanoseconds: u64) {
        self.clock.sleep_until(self.clock.now().saturating_add(nanoseconds)).await;
    }

    /// Ease-out at 60 Hz, paced by elapsed time; the last value is the exact target.
    async fn sweep_hinge(
        &self,
        control: &dyn AndroidEmulatorFoldControlling,
        start: f64,
        target: f64,
        sweep_milliseconds: u64,
    ) -> TrailResult<()> {
        let duration = sweep_milliseconds as f64 / 1_000.0;
        if duration > 0.0 && (target - start).abs() > self.timing.hinge_reach_tolerance_degrees {
            let began = self.now();
            loop {
                let progress = ((self.now() - began) / duration).min(1.0);
                if progress >= 1.0 {
                    break;
                }
                let eased = 1.0 - (1.0 - progress).powi(3);
                control.set_hinge_angle(start + (target - start) * eased).await?;
                self.sleep(self.timing.sweep_frame_nanoseconds).await;
            }
        }
        control.set_hinge_angle(target).await
    }

    /// Waits until the guest lights `expected` (any panel when `None`, inside the hysteresis band).
    async fn wait_for_panel(&self, expected: Option<AndroidFoldPanel>) -> TrailResult<AndroidFoldPanel> {
        let deadline = self.now() + self.timing.panel_settle_timeout_nanoseconds as f64 / 1_000_000_000.0;
        let mut reading = self.guest.read().await?;
        loop {
            let panel = self.lit_panel(&reading).ok();
            if let Some(panel) = panel
                && expected.is_none_or(|expected| expected == panel)
            {
                let mut state = self.lock();
                state.consistency = AndroidFoldConsistency::Consistent;
                state.mismatch_since = None;
                return Ok(panel);
            }
            if self.now() >= deadline {
                let mut error =
                    TrailError::new(TrailErrorCode::Timeout, "The foldable did not light the expected panel in time.")
                        .retryable(true)
                        .detail("litPanel", panel.map_or("unresolved", AndroidFoldPanel::as_str))
                        .detail(
                            "committedState",
                            reading.committed_state.as_ref().map_or("unknown", |state| state.name.as_str()),
                        );
                if let Some(expected) = expected {
                    error = error.detail("expectedPanel", expected.as_str());
                }
                return Err(error);
            }
            self.sleep(self.timing.poll_nanoseconds).await;
            reading = self.guest.read().await?;
        }
    }

    /// Records whether the lit panel agrees with the hinge; returns true while they disagree. A
    /// disagreement that lasts `divergence_confirm_seconds` becomes a divergence (debug-logged).
    fn evaluate(&self, angle: f64, panel: AndroidFoldPanel, reading: &AndroidFoldGuestReading) -> bool {
        let now = self.now();
        let mut state = self.lock();
        let Some(expected) = self.ranges.expected_panel(angle).filter(|expected| *expected != panel) else {
            if let AndroidFoldConsistency::Diverged(previous) = &state.consistency {
                debug_log(
                    "android_fold_divergence_cleared",
                    vec![
                        ("serial", private(&self.serial)),
                        ("litPanel", private(panel.as_str())),
                        ("previous", private(previous.lit_panel.as_str())),
                    ],
                );
            }
            state.consistency = AndroidFoldConsistency::Consistent;
            state.mismatch_since = None;
            return false;
        };
        let since = *state.mismatch_since.get_or_insert(now);
        if now - since < self.timing.divergence_confirm_seconds {
            return true;
        }
        let divergence = AndroidFoldDivergence {
            hinge_angle_degrees: angle,
            expected_panel: expected,
            lit_panel: panel,
            committed_state: reading.committed_state.clone(),
        };
        if state.consistency != AndroidFoldConsistency::Diverged(divergence.clone()) {
            let mut fields: Vec<(&'static str, LogValue)> = vec![("serial", private(&self.serial))];
            fields.extend([
                ("reason", private("guest_device_state_diverged")),
                ("hingeAngleDegrees", private(format_args!("{angle:?}"))),
                ("expectedPanel", private(expected.as_str())),
                ("litPanel", private(panel.as_str())),
                (
                    "committedState",
                    private(reading.committed_state.as_ref().map_or("unknown", |state| state.name.as_str())),
                ),
            ]);
            debug_log("android_fold_divergence", fields);
        }
        state.consistency = AndroidFoldConsistency::Diverged(divergence);
        true
    }

    fn lit_panel(&self, reading: &AndroidFoldGuestReading) -> TrailResult<AndroidFoldPanel> {
        let Some(default_display) = reading.snapshot.default_display else {
            return Err(Self::lit_panel_unresolved(reading, "default_display_unresolved"));
        };
        self.layout
            .panel(default_display.physical_id)
            .ok_or_else(|| Self::lit_panel_unresolved(reading, "default_display_not_built_in"))
    }

    fn fold_state(
        &self,
        panel: AndroidFoldPanel,
        angle: f64,
        orientation: Option<DevicePhysicalOrientation>,
    ) -> TrailResult<DeviceFoldState> {
        // The poses `change` accepts: the hinge ranges decide which panel each one lights.
        let supported: Vec<DevicePose> =
            DevicePose::ALL.iter().copied().filter(|pose| self.ranges.reaches(*pose)).collect();
        DeviceFoldState::new(
            panel.posture(),
            Some(angle),
            self.layout.built_in(panel).port,
            self.layout.panel_count(),
            orientation,
            &supported,
        )
    }

    fn geometry(
        geometry: &ScreenGeometry,
        display: ScreenDisplay,
        orientation: Option<DevicePhysicalOrientation>,
    ) -> TrailResult<ScreenGeometry> {
        ScreenGeometry::new(
            geometry.viewport_in_screen_points,
            geometry.pixel_size,
            geometry.scale,
            orientation,
            Some(display),
            geometry.corner_radii,
        )
    }

    fn lit_panel_unresolved(reading: &AndroidFoldGuestReading, reason: &str) -> TrailError {
        TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "The Android foldable's lit panel could not be resolved from the guest.",
        )
        .detail("capability", "fold")
        .detail("reason", reason)
        .detail(
            "defaultDisplay",
            reading
                .snapshot
                .default_display
                .map_or_else(|| "none".to_owned(), |display| display.physical_id.to_string()),
        )
        .detail("builtInPanels", reading.snapshot.built_in_panels.len().to_string())
    }
}

/// One fold event with its context, keys sorted: the event is Trail's, the values are the device's.
pub(crate) fn debug_log(event: &'static str, mut fields: Vec<(&'static str, LogValue)>) {
    fields.sort_by_key(|(key, _)| *key);
    LOG.debug(event, &fields);
}

fn private(value: impl std::fmt::Display) -> LogValue {
    LogValue::private(value)
}
