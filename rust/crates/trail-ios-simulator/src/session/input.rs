//! Touches, keys and buttons through the Session's HID.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use trail_base::{TrailError, TrailErrorCode, TrailErrorDetail, TrailResult};
use trail_ios_frame::IosHardwareButtonUsage;
use trail_ios_input::{
    DispatchStart, IosSimulatorGuestNotifier, IosSimulatorInputPlan, IosSimulatorInputTransport,
    IosSimulatorInputTransportKind, IosSystemNavigationStyle,
};
use trail_ios_toolchain::{LOG, with_trail_timeout};
use trail_logging::LogValue;
use trail_runtime::{
    HardwareButton, HardwareButtonPhase, InputDuration, InteractivePointerEvent, InteractivePointerPhase,
    MultiTouchGesture, NormalizedPoint, PhysicalInputAction, PlatformActionResult, PlatformInputAction,
    PlatformInputActionRequest,
};

use super::{IosSimulatorSessionConnection, now};

/// Whether an action's first event left the host.
#[derive(Clone, Default)]
struct DispatchState(Arc<AtomicBool>);

impl DispatchState {
    fn started(&self) -> bool {
        self.0.load(Ordering::Acquire)
    }

    fn mark(&self) {
        self.0.store(true, Ordering::Release);
    }

    fn marker(&self) -> DispatchStart {
        let state = self.clone();
        Box::new(move || Box::pin(async move { state.mark() }))
    }
}

/// A hardware button that is down. Dropped while held (the caller gave up), it is released.
struct HeldButton {
    hid: Arc<dyn IosSimulatorInputTransport>,
    usage: IosHardwareButtonUsage,
    held: bool,
}

impl HeldButton {
    async fn release(&mut self) -> TrailResult<()> {
        self.hid.send_hardware_button(self.usage, HardwareButtonPhase::Up).await?;
        self.held = false;
        Ok(())
    }
}

impl Drop for HeldButton {
    fn drop(&mut self) {
        if !self.held {
            return;
        }
        let (hid, usage) = (self.hid.clone(), self.usage);
        tokio::spawn(async move {
            if let Err(error) = hid.send_hardware_button(usage, HardwareButtonPhase::Up).await {
                LOG.debug(
                    "iOS hardware button release after an interrupted hold failed",
                    &[("error", LogValue::error(&error))],
                );
            }
        });
    }
}

/// Whether the action puts a finger on the screen: it lands on a panel, and VoiceOver reads it.
/// Buttons and keys belong to the whole device.
pub(super) fn is_touch(action: &PhysicalInputAction) -> bool {
    use PhysicalInputAction as Action;
    match action {
        Action::Tap { .. }
        | Action::DoubleTap { .. }
        | Action::LongPress { .. }
        | Action::Swipe { .. }
        | Action::Drag { .. }
        | Action::MultiTouch(_) => true,
        Action::TypeFocused { .. }
        | Action::PressKey { .. }
        | Action::Home
        | Action::Back { .. }
        | Action::AppSwitcher
        | Action::Shake
        | Action::PressButton { .. } => false,
    }
}

pub(super) fn physical_action_deadline(action: &PhysicalInputAction, base: Duration) -> Duration {
    use PhysicalInputAction as Action;
    let milliseconds = match action {
        Action::Tap { .. }
        | Action::PressKey { .. }
        | Action::Home
        | Action::Back { .. }
        | Action::AppSwitcher
        | Action::Shake => 2_000,
        Action::DoubleTap { .. } => 3_000,
        Action::LongPress { duration, .. } | Action::Swipe { duration, .. } => duration.milliseconds + 2_000,
        Action::Drag { hold_duration, move_duration, .. } => {
            hold_duration.milliseconds + move_duration.milliseconds + 2_000
        }
        Action::PressButton { hold, .. } => hold.milliseconds + 2_000,
        Action::MultiTouch(gesture) => {
            gesture.duration().map_or(MultiTouchGesture::TAP_HOLD_MILLISECONDS, |d| d.milliseconds) + 2_000
        }
        Action::TypeFocused { text } => text.chars().count() as u64 * 250 + 5_000,
    };
    base.saturating_add(Duration::from_millis(milliseconds))
}

fn unknown_action_error(action_id: &str, cause: &TrailError) -> TrailError {
    TrailError::new(
        TrailErrorCode::ActionOutcomeUnknown,
        "The physical action began, but its terminal dispatch could not be proven.",
    )
    .detail("actionId", action_id)
    .detail("cause", cause.code.as_str())
}

impl IosSimulatorSessionConnection {
    pub(super) async fn perform_input_request(
        &self,
        request: PlatformInputActionRequest,
    ) -> TrailResult<PlatformActionResult> {
        self.require_available()?;
        match request.action {
            PlatformInputAction::Physical(action) => self.perform_physical_action(action, &request.action_id).await,
            PlatformInputAction::Element(action) => {
                let Some(grounding) = request.grounding else {
                    // The Runtime grounds every element action for this platform; an ungrounded one
                    // would have to be resolved again here, on a read nobody showed the caller.
                    return Err(TrailError::new(
                        TrailErrorCode::Internal,
                        "iOS element input arrived without the element the Runtime grounded.",
                    )
                    .detail("actionId", request.action_id));
                };
                self.perform_element_action(action, &request.action_id, &grounding, request.deadline).await
            }
        }
    }

    /// Human pointer phases go straight to the session HID client: the touch-down's display comes
    /// from the host, and ordering with finite input is already owned by the Session mutation
    /// queue.
    pub(super) async fn interactive_pointer(&self, event: &InteractivePointerEvent) -> TrailResult<()> {
        self.require_available()?;
        self.dispatch_interactive_pointer(event).await.map_err(|error| {
            if error.code != TrailErrorCode::Timeout {
                return error;
            }
            // A slow phase says nothing about the Session, and the HID client reconnects on its
            // own. Reported as a transport failure, it fails this gesture without retiring the
            // Session (a timeout retired it, killing the mirror's stream).
            let mut failure = TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The iOS Simulator pointer phase was not dispatched in time.",
            )
            .retryable(true);
            failure.details = error.details;
            failure.detail("cause", "timeout")
        })
    }

    async fn dispatch_interactive_pointer(&self, event: &InteractivePointerEvent) -> TrailResult<()> {
        // A rejected frame is followed by a cancelled frame to lift any fingers already down.
        if event.contacts.iter().any(|contact| contact.phase != InteractivePointerPhase::Cancelled) {
            self.require_voice_over_touch_available().await?;
        }
        let (mut panel, mut voice_over_reads_touch) = (None, false);
        // Later phases stay on the display the gesture began on (held by the HID client).
        if event.phase() == InteractivePointerPhase::Began {
            self.rebind_voice_over_to_touch_if_needed().await?;
            voice_over_reads_touch = self.voice_over_is_on();
            // A single panel reads the stream's live geometry or the host's witness of the turn,
            // both in memory.
            let multi_panel_display =
                if self.is_multi_panel().await? { self.current_screen_geometry().await?.display } else { None };
            let live = self.stream_hub.current_geometry();
            // The host witness is read only when neither answers.
            let witness = if multi_panel_display.is_none() && live.is_none() {
                Some(self.turned_host_seed().await?)
            } else {
                None
            };
            panel = IosSimulatorInputPlan::interactive_pointer_display(
                multi_panel_display,
                live.as_ref(),
                witness.as_ref(),
            );
        }
        let started = now();
        let dispatched = with_trail_timeout(
            self.response_timeout,
            "ios-simulator-interactive-pointer",
            vec![
                TrailErrorDetail::new("gestureId", event.gesture_id.as_str()),
                TrailErrorDetail::new("phase", event.phase().as_str()),
            ],
            self.hid.perform_interactive_pointer(event, panel, voice_over_reads_touch),
        )
        .await;
        LOG.debug(
            "interactive pointer",
            &[
                ("phase", LogValue::public(event.phase().as_str())),
                ("dispatchUs", LogValue::public((now() - started) / 1_000)),
            ],
        );
        dispatched
    }

    /// A hardware button a person holds live: one edge per call, straight to the host HID with the
    /// usage the device's DeviceKit chrome declares.
    pub(super) async fn hardware_button(&self, button: HardwareButton, phase: HardwareButtonPhase) -> TrailResult<()> {
        self.require_available()?;
        let usage = self.hardware_button_usage(button).await?;
        with_trail_timeout(
            self.response_timeout,
            "ios-simulator-hardware-button",
            vec![TrailErrorDetail::new("button", button.as_str()), TrailErrorDetail::new("phase", phase.as_str())],
            self.hid.send_hardware_button(usage, phase),
        )
        .await
    }

    /// The HID usage of a button this device has; a button its chrome does not declare is a typed
    /// refusal, never a silent no-op.
    async fn hardware_button_usage(&self, button: HardwareButton) -> TrailResult<IosHardwareButtonUsage> {
        // The way the device is held decides which button does what on an iPad. Without a geometry
        // the upright jobs apply, as the frame drawn before one arrives shows them. The stream's
        // live geometry when a mirror runs; otherwise the Session's, which knows the turn (the host
        // seed alone is upright and would press the wrong volume button).
        let geometry = match self.stream_hub.current_geometry() {
            Some(live) => Some(live),
            None => match self.current_screen_geometry().await {
                Ok(geometry) => Some(geometry),
                Err(error) => {
                    LOG.debug(
                        "iOS hardware button pressed by its upright job; no screen geometry",
                        &[("button", LogValue::private(button.as_str())), ("cause", LogValue::error(&error))],
                    );
                    None
                }
            },
        };
        let buttons = self.device_frame_resolver.hardware_buttons(geometry.as_ref()).await?;
        buttons.get(&button).copied().ok_or_else(|| {
            TrailError::new(TrailErrorCode::InputUnsupported, "This device has no such hardware button.")
                .detail("button", button.as_str())
        })
    }

    pub(super) async fn perform_physical_action(
        &self,
        action: PhysicalInputAction,
        action_id: &str,
    ) -> TrailResult<PlatformActionResult> {
        let action = match action {
            PhysicalInputAction::Back { best_effort: false } => {
                return Err(TrailError::new(
                    TrailErrorCode::InputUnsupported,
                    "System Back is unavailable on iOS Simulator.",
                ));
            }
            PhysicalInputAction::Back { best_effort: true } => PhysicalInputAction::Swipe {
                from: NormalizedPoint::new(0.02, 0.5)?,
                to: NormalizedPoint::new(0.80, 0.5)?,
                duration: InputDuration::new(300)?,
            },
            action => action,
        };
        let touches = is_touch(&action);
        if touches {
            self.require_voice_over_touch_available().await?;
            self.rebind_voice_over_to_touch_if_needed().await?;
        }
        let dispatch = DispatchState::default();
        match &action {
            PhysicalInputAction::Shake => {
                let shake = async {
                    let started = now();
                    self.guest_notifier.post(IosSimulatorGuestNotifier::SHAKE).await?;
                    Ok(dispatched_since(started))
                };
                self.bounded(&action, action_id, &dispatch, shake).await
            }
            PhysicalInputAction::PressButton { button, hold } => {
                let usage = self.hardware_button_usage(*button).await?;
                let press = self.press_button(usage, Duration::from_millis(hold.milliseconds), &dispatch);
                self.bounded(&action, action_id, &dispatch, press).await
            }
            _ => {
                // The input transport carries every event. Buttons and keys need no panel; a touch
                // on a multi-panel device lands on the host's lit panel.
                let geometry = if touches && self.is_multi_panel().await? {
                    self.current_screen_geometry().await?
                } else {
                    self.host_geometry().await?
                };
                // Indigo can implement these commands as a bottom-edge swipe on devices without a
                // Home button.
                if self.hid.kind() == IosSimulatorInputTransportKind::Indigo
                    && matches!(action, PhysicalInputAction::Home | PhysicalInputAction::AppSwitcher)
                    && IosSystemNavigationStyle::resolve(None, &geometry) == IosSystemNavigationStyle::EdgeGesture
                {
                    self.require_voice_over_touch_available().await?;
                }
                let performed = self.hid.perform(&action, geometry, dispatch.marker());
                self.bounded(&action, action_id, &dispatch, performed).await
            }
        }
    }

    async fn press_button(
        &self,
        usage: IosHardwareButtonUsage,
        hold: Duration,
        dispatch: &DispatchState,
    ) -> TrailResult<PlatformActionResult> {
        dispatch.mark();
        let started = now();
        self.hid.send_hardware_button(usage, HardwareButtonPhase::Down).await?;
        let mut button = HeldButton { hid: self.hid.clone(), usage, held: true };
        tokio::time::sleep(hold).await;
        // Never leave the button held: a release that failed is attempted again when `button` goes.
        button.release().await.map_err(IosSimulatorInputPlan::unknown_outcome)?;
        Ok(dispatched_since(started))
    }

    /// Finite input: ordering with other input is owned by the Session mutation queue, as for
    /// interactive pointer phases.
    async fn bounded(
        &self,
        action: &PhysicalInputAction,
        action_id: &str,
        dispatch: &DispatchState,
        work: impl Future<Output = TrailResult<PlatformActionResult>>,
    ) -> TrailResult<PlatformActionResult> {
        let performed = with_trail_timeout(
            physical_action_deadline(action, self.response_timeout),
            "ios-simulator-physical-input",
            vec![TrailErrorDetail::new("actionId", action_id)],
            work,
        )
        .await;
        performed.map_err(|error| {
            if dispatch.started() || error.code == TrailErrorCode::ActionOutcomeUnknown {
                return unknown_action_error(action_id, &error);
            }
            match error.code {
                TrailErrorCode::InputUnsupported
                | TrailErrorCode::DeviceNotFound
                | TrailErrorCode::DeviceNotReady
                | TrailErrorCode::InvalidArgument => error,
                _ => TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    "The iOS Simulator input could not be dispatched.",
                )
                .retryable(true)
                .detail("actionId", action_id)
                .detail("cause", error.code.as_str()),
            }
        })
    }
}

fn dispatched_since(started: u64) -> PlatformActionResult {
    PlatformActionResult {
        resolution: None,
        resolution_nanoseconds: 0,
        dispatch_nanoseconds: now() - started,
        touches: Vec::new(),
    }
}
