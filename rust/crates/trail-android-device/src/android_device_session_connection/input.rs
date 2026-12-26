//! Touch, keys and buttons of a physical device: the Runner, scrcpy's control socket and adb.

use std::sync::Arc;

use async_trait::async_trait;
use trail_android::log::{INPUT, RUNNER as LOG};
use trail_android::{display_read_error, screen_reader_touch_routing};
use trail_android_stream::{AndroidScrcpyInputDriver, AndroidScrcpyInputTouchScreen};
use trail_base::{CapabilityRequest, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceLockState, PhysicalDeviceDiagnostic};
use trail_logging::LogValue;
use trail_runtime::{
    ElementGrounding, HardwareButton, HardwareButtonPhase, InputConnection, InteractivePointerContact,
    InteractivePointerEvent, InteractivePointerPhase, PerformedTouch, PhysicalInputAction, PlatformActionResult,
    PlatformInputAction, PlatformInputActionRequest, ScreenDisplay,
};

use super::keys::{AndroidDeviceHardwareButtons, AndroidLockScreenKeys};
use super::{AndroidDeviceRunnerPhase, AndroidDeviceSessionConnection, private};

#[derive(Clone)]
pub(super) enum PointerGestureRoute {
    Runner,
    Scrcpy,
    /// Trail's touch screen over scrcpy, on the display the gesture began on.
    TouchScreen(Option<ScreenDisplay>),
}

#[derive(Clone)]
pub(super) struct PointerGesture {
    gesture_id: String,
    route: PointerGestureRoute,
    contacts: Vec<InteractivePointerContact>,
}

fn is_down(contact: &InteractivePointerContact) -> bool {
    !matches!(contact.phase, InteractivePointerPhase::Ended | InteractivePointerPhase::Cancelled)
}

/// The same fingers, all in `phase`.
fn in_phase(
    contacts: &[InteractivePointerContact],
    phase: InteractivePointerPhase,
) -> TrailResult<Vec<InteractivePointerContact>> {
    contacts.iter().map(|contact| InteractivePointerContact::new(contact.id, phase, contact.point)).collect()
}

impl AndroidDeviceSessionConnection {
    pub(super) fn offer_input_capabilities(self: &Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn InputConnection>(|| self.clone());
    }

    fn dispatched(&self, started: u64, touches: Vec<PerformedTouch>) -> PlatformActionResult {
        PlatformActionResult {
            resolution: None,
            resolution_nanoseconds: 0,
            dispatch_nanoseconds: self.clock.now().wrapping_sub(started),
            touches,
        }
    }

    async fn dispatch_input(&self, request: PlatformInputActionRequest) -> TrailResult<PlatformActionResult> {
        let action = match &request.action {
            PlatformInputAction::Physical(action) => action,
            PlatformInputAction::Element(_) => {
                if let Some(reader) = self.screen_reader_touch_request(&request).await?
                    && let PlatformInputAction::Physical(routed) = &reader.request.action
                {
                    return self.perform_over_scrcpy(routed, self.reader_touch_driver().await?).await;
                }
                return self.unlocked_runner("input")?.perform_input(request).await;
            }
        };
        match action {
            // A real device has no sensor Trail can drive.
            PhysicalInputAction::Shake => return Err(Self::physical_unsupported("shake")),
            // A key with modifiers always goes through scrcpy, whatever the Runner's phase: its
            // control socket carries the meta state and the modifier key edges (`adb shell input
            // keyevent` and the Runner's key injection carry neither).
            PhysicalInputAction::PressKey { modifiers, .. } if !modifiers.is_empty() => {
                return self.perform_over_scrcpy(action, self.scrcpy_input_driver()?).await;
            }
            // Several fingers always go through scrcpy, whatever the Runner's phase: its control
            // socket takes one pointer per finger.
            PhysicalInputAction::MultiTouch(gesture) => {
                self.refuse_failed_runner()?;
                let started = self.clock.now();
                let touches = self.reader_touch_driver().await?.multi_touch(gesture).await?;
                return Ok(self.dispatched(started, touches));
            }
            PhysicalInputAction::PressButton { button, hold } => {
                let key_code = AndroidDeviceHardwareButtons::key_code(*button)?;
                let long_press = hold.milliseconds >= AndroidDeviceHardwareButtons::LONG_PRESS_THRESHOLD_MILLISECONDS;
                let started = self.clock.now();
                self.send_hardware_key_event(key_code, long_press, *button).await?;
                return Ok(self.dispatched(started, Vec::new()));
            }
            _ => {}
        }
        // Touch and keys reach the lock screen too, so the user's PIN can be entered.
        if !self.runner_is_ready() {
            // No Runner before the first unlock after a boot: keys go through adb (the PIN never
            // rides a process argument), touches through scrcpy's control socket.
            if let Some(command) = AndroidLockScreenKeys::shell_command(action) {
                return self.type_on_lock_screen(command).await;
            }
            let driver = match action {
                PhysicalInputAction::Tap { .. }
                | PhysicalInputAction::DoubleTap { .. }
                | PhysicalInputAction::LongPress { .. }
                | PhysicalInputAction::Swipe { .. }
                | PhysicalInputAction::Drag { .. } => self.reader_touch_driver().await?,
                _ => self.scrcpy_input_driver()?,
            };
            return self.perform_over_scrcpy(action, driver).await;
        }
        // With TalkBack exploring by touch, finger gestures go through Trail's touch screen so
        // TalkBack sees them, just as on a real finger.
        if let Some(reader) = self.screen_reader_touch_request(&request).await? {
            if let PlatformInputAction::Physical(PhysicalInputAction::Swipe { from, to, duration }) =
                &reader.request.action
                && reader.two_fingers
            {
                let started = self.clock.now();
                let nanoseconds = duration.milliseconds.wrapping_mul(1_000_000);
                self.scrcpy_input_driver()?.two_finger_swipe(*from, *to, nanoseconds).await?;
                return Ok(self.dispatched(started, Vec::new()));
            }
            if let PlatformInputAction::Physical(routed) = &reader.request.action {
                return self.perform_over_scrcpy(routed, self.reader_touch_driver().await?).await;
            }
        }
        match self.runner("input")?.perform_input(request.clone()).await {
            Err(error) if error.code == TrailErrorCode::TargetNotActionable => {
                // The keyguard's PIN/password entry is no editable field to accessibility, so the
                // Runner types nothing there ("no focused editable field"). adb's key injection
                // reaches it: only for keys and typing, only while the lock screen is up.
                if self.lock_state() != DeviceLockState::Locked {
                    return Err(error);
                }
                match AndroidLockScreenKeys::shell_command(action) {
                    Some(command) => self.type_on_lock_screen(command).await,
                    None => Err(error),
                }
            }
            performed => performed,
        }
    }

    async fn type_on_lock_screen(&self, command: String) -> TrailResult<PlatformActionResult> {
        let started = self.clock.now();
        if (self.socket_shell)(self.serial.clone(), command).await.is_err() {
            // What was typed is the user's credential: the error (which names the command) is
            // neither logged nor passed on.
            INPUT.debug("android_device_lock_screen_keys_failed", &[("serial", private(&self.serial))]);
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The Android device did not take the keys on its lock screen.",
            )
            .retryable(true)
            .detail("operation", "android-lock-screen-keys"));
        }
        Ok(self.dispatched(started, Vec::new()))
    }

    // Live pointer

    async fn interactive_pointer(&self, event: InteractivePointerEvent) -> TrailResult<()> {
        let active = self.state().pointer_gesture.clone();
        match active {
            Some(active) if active.gesture_id == event.gesture_id => {
                if matches!(active.route, PointerGestureRoute::Runner) && event.finger_count() > 1 {
                    self.migrate_pointer_gesture_to_scrcpy(&active, &event).await
                } else {
                    self.send_pointer(event, active.route).await
                }
            }
            Some(_) => {
                Err(TrailError::new(TrailErrorCode::ClaimConflict, "An interactive pointer gesture is already active."))
            }
            None => self.begin_pointer_gesture(event).await,
        }
    }

    /// With TalkBack exploring by touch a gesture goes through Trail's touch screen. Otherwise it
    /// starts on the Runner when it is one finger and the Runner is ready, on scrcpy's control
    /// socket when not.
    async fn begin_pointer_gesture(&self, event: InteractivePointerEvent) -> TrailResult<()> {
        if !event.contacts.iter().all(|contact| contact.phase == InteractivePointerPhase::Began) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The interactive pointer phase is stale or out of order.",
            ));
        }
        let route = if self.screen_reader_explores_touch().await {
            PointerGestureRoute::TouchScreen(self.current_geometry().await?.display)
        } else if event.finger_count() == 1 && self.runner_is_ready() {
            PointerGestureRoute::Runner
        } else {
            PointerGestureRoute::Scrcpy
        };
        self.send_pointer(event, route).await
    }

    /// Sends one frame on `route` and keeps the gesture's fingers; the final frame ends it, also
    /// when it fails (keeping it would refuse every next touch).
    async fn send_pointer(&self, event: InteractivePointerEvent, route: PointerGestureRoute) -> TrailResult<()> {
        let is_final = event.is_final();
        let gesture = PointerGesture {
            gesture_id: event.gesture_id.clone(),
            route: route.clone(),
            contacts: event.contacts.iter().filter(|contact| is_down(contact)).cloned().collect(),
        };
        if let Err(error) = self.send_pointer_frame(event, &route).await {
            if is_final {
                self.state().pointer_gesture = None;
            }
            return Err(error);
        }
        self.state().pointer_gesture = (!is_final).then_some(gesture);
        Ok(())
    }

    async fn send_pointer_frame(&self, event: InteractivePointerEvent, route: &PointerGestureRoute) -> TrailResult<()> {
        match route {
            PointerGestureRoute::Runner => self.runner("interactivePointer")?.perform_interactive_pointer(event).await,
            PointerGestureRoute::Scrcpy => self.scrcpy_input_driver()?.perform_pointer(&event).await,
            PointerGestureRoute::TouchScreen(display) => {
                self.scrcpy_touch_screen_driver(*display)?.perform_pointer(&event).await
            }
        }
    }

    /// A new finger came down on a gesture the Runner holds with one: cancel the Runner's finger at
    /// its last point and continue the gesture on scrcpy with every finger still down beginning in
    /// this frame. The gesture stays on scrcpy until its end.
    async fn migrate_pointer_gesture_to_scrcpy(
        &self,
        active: &PointerGesture,
        event: &InteractivePointerEvent,
    ) -> TrailResult<()> {
        self.state().pointer_gesture = None;
        if let Err(error) = self.cancel_runner_finger(active, event.sequence).await {
            // Best effort: the gesture goes on over scrcpy either way.
            LOG.debug(
                "android_pointer_migration_runner_cancel_failed",
                &[("gesture", private(&event.gesture_id)), ("error", LogValue::error(&error))],
            );
        }
        let still_down: Vec<_> = event.contacts.iter().filter(|contact| is_down(contact)).cloned().collect();
        if still_down.is_empty() {
            return Ok(());
        }
        let down = in_phase(&still_down, InteractivePointerPhase::Began)?;
        let migrated = InteractivePointerEvent::new(event.gesture_id.clone(), event.sequence, down.clone())?;
        // Recorded before the send: if it fails after a finger went down, the daemon's cancel frame
        // and the teardown still find the gesture and lift its fingers.
        self.state().pointer_gesture = Some(PointerGesture {
            gesture_id: event.gesture_id.clone(),
            route: PointerGestureRoute::Scrcpy,
            contacts: down,
        });
        self.send_pointer(migrated, PointerGestureRoute::Scrcpy).await
    }

    async fn cancel_runner_finger(&self, active: &PointerGesture, sequence: u64) -> TrailResult<()> {
        let Some(held) = active.contacts.get(..1) else { return Ok(()) };
        let contacts = in_phase(held, InteractivePointerPhase::Cancelled)?;
        let cancel = InteractivePointerEvent::new(active.gesture_id.clone(), sequence, contacts)?;
        self.runner("interactivePointer")?.perform_interactive_pointer(cancel).await
    }

    /// Lifts the fingers of a live pointer gesture still down; best-effort, logged.
    pub(super) async fn lift_pointer_gesture(&self) {
        let Some(active) = self.state().pointer_gesture.take() else { return };
        let lifted = async {
            if matches!(active.route, PointerGestureRoute::Runner) {
                return self.cancel_runner_finger(&active, i64::MAX as u64).await;
            }
            let contacts = in_phase(&active.contacts, InteractivePointerPhase::Ended)?;
            let lift = InteractivePointerEvent::new(active.gesture_id.clone(), u64::MAX, contacts)?;
            self.send_pointer_frame(lift, &active.route).await
        }
        .await;
        if let Err(error) = lifted {
            LOG.debug("android_pointer_gesture_release_failed", &[("error", LogValue::error(&error))]);
        }
    }

    // scrcpy

    fn refuse_failed_runner(&self) -> TrailResult<()> {
        match self.runner_phase() {
            AndroidDeviceRunnerPhase::Failed(error) => Err(error),
            _ => Ok(()),
        }
    }

    /// Touches and system keys through scrcpy, before the Runner or for the screen reader: the
    /// mirror's own control socket, started here when no viewer started it.
    async fn perform_over_scrcpy(
        &self,
        action: &PhysicalInputAction,
        driver: AndroidScrcpyInputDriver,
    ) -> TrailResult<PlatformActionResult> {
        self.refuse_failed_runner()?;
        let started = self.clock.now();
        driver.perform(action).await?;
        // The touch it made, for an element action routed here (the screen reader's finger): the
        // Runtime shows and records it.
        Ok(self.dispatched(started, PerformedTouch::from_action(action, 0).into_iter().collect()))
    }

    /// The driver whose fingers TalkBack reads while it explores by touch.
    async fn reader_touch_driver(&self) -> TrailResult<AndroidScrcpyInputDriver> {
        if !self.screen_reader_explores_touch().await {
            return self.scrcpy_input_driver();
        }
        self.scrcpy_touch_screen_driver(self.current_geometry().await?.display)
    }

    fn scrcpy_touch_screen_driver(&self, display: Option<ScreenDisplay>) -> TrailResult<AndroidScrcpyInputDriver> {
        let mut driver = self.scrcpy_input_driver()?;
        driver.touch_screen =
            Some(AndroidScrcpyInputTouchScreen { channels: self.scrcpy_touch_screens.clone(), display });
        Ok(driver)
    }

    pub(super) fn scrcpy_input_driver(&self) -> TrailResult<AndroidScrcpyInputDriver> {
        let stream_hub = self.stream_hub()?;
        let reader = Arc::new(self.display_geometry_reader());
        Ok(AndroidScrcpyInputDriver {
            stream_hub,
            geometry: Arc::new(move || {
                let reader = reader.clone();
                Box::pin(async move { reader.read().await.map_err(display_read_error) })
            }),
            clock: self.clock.clone(),
            touch_screen: None,
        })
    }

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

    // Hardware buttons

    async fn hardware_button(&self, button: HardwareButton, phase: HardwareButtonPhase) -> TrailResult<()> {
        let _admission = self.admit_operation()?;
        // Validated on both edges so an unsupported button fails fast on press.
        let key_code = AndroidDeviceHardwareButtons::key_code(button)?;
        let pressed_at = {
            let mut state = self.state();
            match phase {
                HardwareButtonPhase::Down => {
                    state.held_buttons.insert(button, self.clock.now());
                    None
                }
                HardwareButtonPhase::Up => state.held_buttons.remove(&button),
            }
        };
        let Some(pressed_at) = pressed_at else { return Ok(()) };
        let elapsed = self.clock.now().wrapping_sub(pressed_at);
        let long_press = elapsed >= AndroidDeviceHardwareButtons::LONG_PRESS_THRESHOLD_NANOSECONDS;
        self.reporting_disconnection(self.send_hardware_key_event(key_code, long_press, button)).await
    }

    async fn send_hardware_key_event(
        &self,
        key_code: i32,
        long_press: bool,
        button: HardwareButton,
    ) -> TrailResult<()> {
        let command = AndroidDeviceHardwareButtons::shell_command(key_code, long_press);
        (self.socket_shell)(self.serial.clone(), command).await.map_err(|error| {
            INPUT.debug(
                "android_device_hardware_button_failed",
                &[
                    ("serial", private(&self.serial)),
                    ("button", private(button.as_str())),
                    ("longPress", LogValue::public(long_press)),
                    ("error", private(error)),
                ],
            );
            TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The Android device did not take the hardware button press over adb.",
            )
            .retryable(true)
            .detail("operation", "android-hardware-button")
            .detail("button", button.as_str())
        })
    }

    fn physical_unsupported(capability: &str) -> TrailError {
        TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "A physical Android device offers no channel for this capability.",
        )
        .detail("reason", PhysicalDeviceDiagnostic::PhysicalUnsupported.as_str())
        .detail("capability", capability)
    }
}

#[async_trait]
impl InputConnection for AndroidDeviceSessionConnection {
    fn element_grounding(&self) -> ElementGrounding {
        ElementGrounding::Runtime
    }

    async fn perform_input(&self, request: PlatformInputActionRequest) -> TrailResult<PlatformActionResult> {
        self.admitted(self.dispatch_input(request)).await
    }

    async fn perform_interactive_pointer(&self, event: InteractivePointerEvent) -> TrailResult<()> {
        self.admitted(self.interactive_pointer(event)).await
    }

    async fn perform_hardware_button(&self, button: HardwareButton, phase: HardwareButtonPhase) -> TrailResult<()> {
        self.hardware_button(button, phase).await
    }
}
