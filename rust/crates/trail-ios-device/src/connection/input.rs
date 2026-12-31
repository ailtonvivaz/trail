//! Touch, buttons and keys over the universal HID service of the generation's tunnel. Points
//! arrive normalized to the screen geometry's space (the interface's) and are sent normalized to
//! the portrait panel.

use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{OnDrop, TrailError, TrailErrorCode, TrailErrorDetail, TrailResult, monotonic_deadline};
use trail_device::PhysicalDeviceDiagnostic;
use trail_ios_device_contracts::{
    IosDeviceButtonUsage, IosDeviceDigitizerPhase, IosDeviceFailureContainment, IosDeviceInputEdge,
    IosDeviceInputFailure, IosDeviceKeyMap, IosDevicePanelPoint, IosDeviceScreenEdge, IosDeviceTouchContact,
    IosDeviceTouchPhase,
};
use trail_logging::LogValue;
use trail_runtime::{
    ElementGrounding, HardwareButton, HardwareButtonPhase, InputConnection, InteractivePointerEvent,
    InteractivePointerPhase, MultiTouchGesture, MultiTouchPhase, MultiTouchSink, NormalizedPoint, PerformedTouch,
    PhysicalInputAction, PlatformActionResult, PlatformInputAction, PlatformInputActionRequest, ScreenEdges,
};

use super::input_senders::{IosDeviceControl, IosDeviceEdgeSender, IosDeviceTouchSender};
use super::{IosDeviceSessionConnection, LOG, PointerContact, locked};

const TAP_HOLD: Duration = Duration::from_millis(50);
const MOVE_STEP: Duration = Duration::from_millis(16);
/// A scroll's swipe. Measured on an iPhone: a finger lifted at full speed after 700 ms left the list
/// moving for more than a second, and one that brakes for 500 ms carried it as far as the finger went.
const SCROLL_SWIPE: Duration = Duration::from_millis(500);
const DOUBLE_TAP_GAP: Duration = Duration::from_millis(100);
const HOME_DOUBLE_PRESS_GAP: Duration = Duration::from_millis(120);
const BUTTON_HOLD: Duration = Duration::from_millis(80);
const KEY_INTERVAL: Duration = Duration::from_millis(30);
const HAND_OVER_SETTLE: Duration = Duration::from_millis(50);

/// How the finger covers its path.
#[derive(Clone, Copy)]
enum Pace {
    Even,
    /// Slower and slower, almost still when it lifts: the content stops with it.
    Braking,
}

impl Pace {
    /// How far along the path the finger is after `elapsed` of its time, both from 0 to 1.
    fn progress(self, elapsed: f64) -> f64 {
        match self {
            Self::Even => elapsed,
            Self::Braking => 1.0 - (1.0 - elapsed).powi(2),
        }
    }
}

fn pointer_context(event: &InteractivePointerEvent) -> [TrailErrorDetail; 3] {
    [
        TrailErrorDetail::new("gestureId", event.gesture_id.as_str()),
        TrailErrorDetail::new("sequence", event.sequence.to_string()),
        TrailErrorDetail::new("phase", event.phase().as_str()),
    ]
}

fn unsupported(capability: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InputUnsupported, "This input is not available on a physical iPhone.")
        .detail("reason", PhysicalDeviceDiagnostic::PhysicalUnsupported.as_str())
        .detail("capability", capability)
}

fn untypeable(character: &str) -> TrailError {
    TrailError::new(
        TrailErrorCode::InputUnsupported,
        format!(
            "The physical iPhone's keyboard cannot type \"{character}\": only the U.S. layout's characters and \
             accented Latin letters can be typed."
        ),
    )
    .detail("reason", "character_untypeable")
}

/// The frames of a multi-finger plan as contact reports, keeping the device's answer to the first
/// one it refused.
struct PlanSink<'a> {
    connection: &'a IosDeviceSessionConnection,
    delivered: AtomicUsize,
    failure: Mutex<Option<IosDeviceInputFailure>>,
}

#[async_trait]
impl MultiTouchSink for PlanSink<'_> {
    async fn send(&self, points: &[NormalizedPoint], phase: MultiTouchPhase) -> Result<(), TrailError> {
        let contacts: Vec<_> = points
            .iter()
            .enumerate()
            .map(|(index, point)| IosDeviceTouchContact {
                id: index as u8 + 1,
                touching: phase != MultiTouchPhase::Up,
                point: IosDevicePanelPoint::normalized(self.connection.panel_point(*point)),
            })
            .collect();
        match self.connection.generation.send_touch_contacts(&contacts).await {
            Ok(()) => {
                self.delivered.fetch_add(1, Ordering::Relaxed);
                Ok(())
            }
            Err(failure) => {
                let message = failure.message().to_owned();
                locked(&self.failure).get_or_insert(failure);
                Err(TrailError::new(TrailErrorCode::Internal, message))
            }
        }
    }
}

impl IosDeviceSessionConnection {
    pub(super) fn admit_input(&self) -> TrailResult<()> {
        self.require_open()
    }

    pub(super) async fn sleep_input(&self, duration: Duration) {
        if !duration.is_zero() {
            self.clock.sleep_for(duration).await;
        }
    }

    /// The error of a touch, button or key the device did not take.
    pub(super) fn input_failure(
        &self,
        failure: IosDeviceInputFailure,
        delivered: usize,
        context: &[TrailErrorDetail],
    ) -> TrailError {
        LOG.debug(
            "physical device touch not completed",
            &[
                ("device", LogValue::id(&self.udid)),
                ("delivered", LogValue::public(delivered)),
                ("detail", LogValue::private(failure.message())),
            ],
        );
        IosDeviceFailureContainment::input_error(&failure, delivered, &self.device_id, true, context, None)
    }

    /// Sends a touch action whose points are already the panel's. `scrolls` is a scroll's own swipe.
    pub(super) async fn send_panel_touches(
        &self,
        action: &PhysicalInputAction,
        scrolls: bool,
        context: Vec<TrailErrorDetail>,
    ) -> TrailResult<()> {
        let mut sender = IosDeviceTouchSender::new(self, context);
        let sent = self.run_touches(action, scrolls, &mut sender).await;
        if sent.is_err() {
            // A gesture cut off with the finger down releases it, best effort.
            sender.release_if_down().await;
        }
        sent
    }

    async fn run_touches(
        &self,
        action: &PhysicalInputAction,
        scrolls: bool,
        sender: &mut IosDeviceTouchSender<'_>,
    ) -> TrailResult<()> {
        use IosDeviceTouchPhase as Phase;
        use PhysicalInputAction as Action;
        match action {
            Action::Tap { point } => self.tap(*point, sender, Duration::ZERO).await,
            Action::DoubleTap { point } => {
                self.tap(*point, sender, DOUBLE_TAP_GAP).await?;
                self.tap(*point, sender, Duration::ZERO).await
            }
            Action::LongPress { point, duration } => {
                sender.send(Phase::Down, *point).await?;
                self.sleep_input(Duration::from_millis(duration.milliseconds)).await;
                sender.send(Phase::Up, *point).await
            }
            Action::Swipe { from, to, duration } => {
                sender.send(Phase::Down, *from).await?;
                let (duration, pace) = if scrolls {
                    (SCROLL_SWIPE, Pace::Braking)
                } else {
                    (Duration::from_millis(duration.milliseconds), Pace::Even)
                };
                self.move_finger(*from, *to, duration, pace, sender).await?;
                sender.send(Phase::Up, *to).await
            }
            Action::Drag { from, to, hold_duration, move_duration } => {
                sender.send(Phase::Down, *from).await?;
                self.sleep_input(Duration::from_millis(hold_duration.milliseconds)).await;
                self.move_finger(*from, *to, Duration::from_millis(move_duration.milliseconds), Pace::Even, sender)
                    .await?;
                sender.send(Phase::Up, *to).await
            }
            Action::TypeFocused { .. }
            | Action::PressKey { .. }
            | Action::Home
            | Action::AppSwitcher
            | Action::PressButton { .. } => {
                Err(TrailError::new(TrailErrorCode::Internal, "A button or key action reached the touch path."))
            }
            Action::MultiTouch(_) => {
                Err(TrailError::new(TrailErrorCode::Internal, "A multi-finger action reached the single-finger path."))
            }
            Action::Back { .. } => Err(unsupported("systemNavigation")),
            Action::Shake => Err(unsupported("shake")),
        }
    }

    async fn tap(
        &self,
        point: NormalizedPoint,
        sender: &mut IosDeviceTouchSender<'_>,
        gap: Duration,
    ) -> TrailResult<()> {
        sender.send(IosDeviceTouchPhase::Down, point).await?;
        self.sleep_input(TAP_HOLD).await;
        // The HID report is timestamped on send. Time spent waiting for the lift to return
        // already counts towards the interval the app sees between taps.
        let next_down = monotonic_deadline(gap, self.clock.now());
        sender.send(IosDeviceTouchPhase::Up, point).await?;
        if !gap.is_zero() {
            self.clock.sleep_until(next_down).await;
        }
        Ok(())
    }

    async fn move_finger(
        &self,
        from: NormalizedPoint,
        to: NormalizedPoint,
        duration: Duration,
        pace: Pace,
        sender: &mut IosDeviceTouchSender<'_>,
    ) -> TrailResult<()> {
        let steps = u32::try_from(duration.as_nanos() / MOVE_STEP.as_nanos()).unwrap_or(u32::MAX).max(1);
        let step_duration = duration / steps;
        for step in 1..=steps {
            self.sleep_input(step_duration).await;
            let progress = pace.progress(f64::from(step) / f64::from(steps));
            let point = NormalizedPoint::new(from.x + (to.x - from.x) * progress, from.y + (to.y - from.y) * progress)?;
            sender.send(IosDeviceTouchPhase::Move, point).await?;
        }
        Ok(())
    }

    pub(super) async fn run_controls(
        &self,
        action: &PhysicalInputAction,
        context: Vec<TrailErrorDetail>,
    ) -> TrailResult<()> {
        let mut sender = IosDeviceEdgeSender::new(self, context);
        let sent = self.send_controls(action, &mut sender).await;
        if sent.is_err() {
            sender.release_held().await;
        }
        sent
    }

    async fn send_controls(
        &self,
        action: &PhysicalInputAction,
        sender: &mut IosDeviceEdgeSender<'_>,
    ) -> TrailResult<()> {
        use IosDeviceControl as Control;
        use PhysicalInputAction as Action;
        let home = Control::Button(IosDeviceButtonUsage::HOME);
        match action {
            Action::Home => {
                sender.press(home, BUTTON_HOLD).await?;
                self.home_press.record(self.clock.as_ref());
                Ok(())
            }
            // Home pressed twice, as on an iPhone with a Home button; an iPhone without one takes
            // the same.
            Action::AppSwitcher => {
                sender.press(home, BUTTON_HOLD).await?;
                self.sleep_input(HOME_DOUBLE_PRESS_GAP).await;
                sender.press(home, BUTTON_HOLD).await?;
                self.home_press.record(self.clock.as_ref());
                Ok(())
            }
            Action::PressButton { button, hold } => {
                let usage = button_usage(*button)?;
                let hold = Duration::from_millis(hold.milliseconds).max(BUTTON_HOLD);
                sender.press(Control::Button(usage), hold).await
            }
            Action::PressKey { key, modifiers } => {
                let stroke = IosDeviceKeyMap::stroke(*key, modifiers);
                for modifier in &stroke.modifiers {
                    sender.send(Control::Key(*modifier), IosDeviceInputEdge::Down).await?;
                }
                sender.press(Control::Key(stroke.usage), KEY_INTERVAL).await?;
                for modifier in stroke.modifiers.iter().rev() {
                    sender.send(Control::Key(*modifier), IosDeviceInputEdge::Up).await?;
                }
                Ok(())
            }
            Action::TypeFocused { text } => {
                let strokes = IosDeviceKeyMap::strokes(text).map_err(|refused| untypeable(&refused.character))?;
                for stroke in strokes {
                    for modifier in &stroke.modifiers {
                        sender.send(Control::Key(*modifier), IosDeviceInputEdge::Down).await?;
                    }
                    sender.press(Control::Key(stroke.usage), KEY_INTERVAL).await?;
                    for modifier in stroke.modifiers.iter().rev() {
                        sender.send(Control::Key(*modifier), IosDeviceInputEdge::Up).await?;
                    }
                    self.sleep_input(KEY_INTERVAL).await;
                }
                Ok(())
            }
            _ => Err(TrailError::new(TrailErrorCode::Internal, "A touch action reached the button and key path.")),
        }
    }

    /// Lifts the single-finger path's contact before the gesture goes on as a multi-finger report.
    async fn hand_over_single_contact(&self, event: &InteractivePointerEvent) -> TrailResult<()> {
        let single = locked(&self.pointer_contact).take_if(|contact| contact.gesture_id == event.gesture_id);
        let Some(single) = single else { return Ok(()) };
        let lifted = if single.edge == IosDeviceScreenEdge::None {
            self.generation.touch(IosDeviceTouchPhase::Up, single.point).await
        } else {
            self.generation.digitizer(IosDeviceDigitizerPhase::End, single.point, single.edge).await
        };
        if let Err(failure) = lifted {
            LOG.debug(
                "physical device single-finger release before multi-finger hand-over failed",
                &[
                    ("device", LogValue::id(&self.udid)),
                    ("gesture", LogValue::id(&event.gesture_id)),
                    ("error.type", LogValue::error_type(&failure)),
                    ("error", LogValue::error(&failure)),
                ],
            );
            return Err(self.input_failure(failure, 0, &pointer_context(event)));
        }
        // A lift and a landing at the same point back to back can leave the first touch down for
        // good; the multi-finger report waits for the lift to settle.
        self.sleep_input(HAND_OVER_SETTLE).await;
        Ok(())
    }

    async fn perform_multi_finger_pointer(&self, event: &InteractivePointerEvent) -> TrailResult<()> {
        let now = self.clock.now();
        let contacts: Vec<_> = {
            let mut identifiers = locked(&self.contact_identifiers);
            event
                .contacts
                .iter()
                .map(|contact| {
                    let touching =
                        matches!(contact.phase, InteractivePointerPhase::Began | InteractivePointerPhase::Moved);
                    IosDeviceTouchContact {
                        id: identifiers.identifier(contact.id, touching, now),
                        touching,
                        point: IosDevicePanelPoint::normalized(self.panel_point(contact.point)),
                    }
                })
                .collect()
        };
        let still_down: Vec<_> = contacts.iter().copied().filter(|contact| contact.touching).collect();
        // The first frame of a gesture (or the one that hands a single finger over) has no entry
        // yet; the daemon already checked the order of the frames.
        if locked(&self.multi_finger_contact).as_ref().is_some_and(|(gesture, _)| *gesture != event.gesture_id) {
            return Err(TrailError::new(
                TrailErrorCode::ClaimConflict,
                "An interactive pointer gesture is already active.",
            ));
        }
        if let Err(failure) = self.generation.send_touch_contacts(&contacts).await {
            LOG.debug(
                "physical device multi-finger pointer phase failed",
                &[
                    ("device", LogValue::id(&self.udid)),
                    ("gesture", LogValue::id(&event.gesture_id)),
                    ("fingers", LogValue::public(event.finger_count())),
                    ("phase", LogValue::public(event.phase().as_str())),
                    ("error.type", LogValue::error_type(&failure)),
                    ("error", LogValue::error(&failure)),
                ],
            );
            // A failed final frame still ends the gesture: keeping it would refuse every next
            // touch.
            if event.is_final() {
                *locked(&self.multi_finger_contact) = None;
            }
            return Err(self.input_failure(failure, 0, &pointer_context(event)));
        }
        *locked(&self.multi_finger_contact) = (!still_down.is_empty()).then(|| (event.gesture_id.clone(), still_down));
        Ok(())
    }

    pub(super) async fn lift_live_multi_finger_contacts(&self) {
        let Some((gesture, contacts)) = locked(&self.multi_finger_contact).take() else { return };
        let lifted: Vec<_> =
            contacts.iter().map(|contact| IosDeviceTouchContact { touching: false, ..*contact }).collect();
        let now = self.clock.now();
        locked(&self.contact_identifiers).release_all(now);
        if let Err(error) = self.generation.send_touch_contacts(&lifted).await {
            LOG.debug(
                "physical device multi-finger pointer release failed",
                &[
                    ("device", LogValue::id(&self.udid)),
                    ("gesture", LogValue::id(&gesture)),
                    ("error.type", LogValue::error_type(&error)),
                    ("error", LogValue::error(&error)),
                ],
            );
        }
    }

    async fn perform_multi_touch(
        &self,
        gesture: &MultiTouchGesture,
        context: &[TrailErrorDetail],
    ) -> TrailResult<Vec<PerformedTouch>> {
        let viewport = self.current_screen_geometry().await?.viewport_in_screen_points;
        if !(viewport.width > 0.0 && viewport.height > 0.0) {
            return Err(
                self.not_ready("The screen has no size to place the fingers on.", "screen_geometry_unavailable")
            );
        }
        let plan = gesture.plan(viewport.width / viewport.height)?;
        let sink = PlanSink { connection: self, delivered: AtomicUsize::new(0), failure: Mutex::default() };
        let played = plan
            .play(
                |milliseconds| async move {
                    self.sleep_input(Duration::from_millis(milliseconds)).await;
                    Ok(())
                },
                &sink,
                |error| {
                    LOG.debug(
                        "physical device multi-finger lift after a cut gesture failed",
                        &[("device", LogValue::id(&self.udid)), ("error", LogValue::error(&error))],
                    );
                },
            )
            .await;
        if let Err(error) = played {
            let delivered = sink.delivered.load(Ordering::Relaxed);
            LOG.debug(
                "physical device multi-finger gesture failed",
                &[
                    ("device", LogValue::id(&self.udid)),
                    ("fingers", LogValue::public(plan.finger_count())),
                    ("delivered", LogValue::public(delivered)),
                    ("error.type", LogValue::error_type(&error)),
                    ("error", LogValue::error(&error)),
                ],
            );
            let failure = locked(&sink.failure).take();
            return Err(match failure {
                Some(failure) => self.input_failure(failure, delivered, context),
                None => error,
            });
        }
        Ok(gesture.performed_touches(&plan, 0))
    }

    async fn perform_physical(
        &self,
        action: &PhysicalInputAction,
        scrolls: bool,
        action_id: &str,
    ) -> TrailResult<PlatformActionResult> {
        let started = self.clock.now();
        let context = vec![TrailErrorDetail::new("actionId", action_id)];
        let touches = match action {
            PhysicalInputAction::MultiTouch(gesture) => self.perform_multi_touch(gesture, &context).await?,
            PhysicalInputAction::Home
            | PhysicalInputAction::AppSwitcher
            | PhysicalInputAction::PressButton { .. }
            | PhysicalInputAction::TypeFocused { .. }
            | PhysicalInputAction::PressKey { .. } => {
                self.run_controls(action, context).await?;
                PerformedTouch::from_action(action, 0).into_iter().collect()
            }
            _ => {
                // The point is in the screen geometry's space (the interface's): to the portrait
                // panel, once.
                let panel = map_points(action, |point| self.panel_point(point));
                self.send_panel_touches(&panel, scrolls, context).await?;
                PerformedTouch::from_action(action, 0).into_iter().collect()
            }
        };
        Ok(PlatformActionResult {
            resolution: None,
            resolution_nanoseconds: 0,
            dispatch_nanoseconds: self.clock.now().wrapping_sub(started),
            touches,
        })
    }
}

fn button_usage(button: HardwareButton) -> TrailResult<IosDeviceButtonUsage> {
    IosDeviceButtonUsage::from_button(button).ok_or_else(|| unsupported(&format!("hardwareButton.{}", button.as_str())))
}

fn map_points(
    action: &PhysicalInputAction,
    convert: impl Fn(NormalizedPoint) -> NormalizedPoint,
) -> PhysicalInputAction {
    let mut mapped = action.clone();
    match &mut mapped {
        PhysicalInputAction::Tap { point }
        | PhysicalInputAction::DoubleTap { point }
        | PhysicalInputAction::LongPress { point, .. } => *point = convert(*point),
        PhysicalInputAction::Swipe { from, to, .. } | PhysicalInputAction::Drag { from, to, .. } => {
            *from = convert(*from);
            *to = convert(*to);
        }
        _ => {}
    }
    mapped
}

#[async_trait]
impl InputConnection for IosDeviceSessionConnection {
    fn element_grounding(&self) -> ElementGrounding {
        ElementGrounding::Runtime
    }

    async fn perform_input(&self, request: PlatformInputActionRequest) -> TrailResult<PlatformActionResult> {
        self.admit_input()?;
        // Delivered or not, the screen may have changed.
        let _activity = OnDrop::new(|| self.activity.fire());
        match &request.action {
            PlatformInputAction::Physical(action) => {
                self.perform_physical(action, request.scrolls_past_screen_reader, &request.action_id).await
            }
            PlatformInputAction::Element(action) => self.perform_element_input(action, &request).await,
        }
    }

    async fn perform_interactive_pointer(&self, event: InteractivePointerEvent) -> TrailResult<()> {
        self.admit_input()?;
        let ended = event.phase() == InteractivePointerPhase::Ended;
        let _activity = OnDrop::new(move || {
            if ended {
                self.activity.fire();
            }
        });
        // Fingers are per contact: a gesture that began with one finger stays on the single-finger
        // path while it is alone, and moves to the multi-finger report once a second finger is down
        // (the first finger is lifted on the single path and goes down again in the report). A
        // gesture on that report stays there until it ends, even back down to one finger.
        let on_multi_finger =
            locked(&self.multi_finger_contact).as_ref().is_some_and(|(gesture, _)| *gesture == event.gesture_id);
        if on_multi_finger || event.finger_count() > 1 {
            if !on_multi_finger {
                self.hand_over_single_contact(&event).await?;
            }
            return self.perform_multi_finger_pointer(&event).await;
        }
        let point = IosDevicePanelPoint::normalized(self.panel_point(event.point()));
        let phase = event.phase();
        let edge = if phase == InteractivePointerPhase::Began {
            // The edge is the panel's (where the system gesture starts), not the turned
            // interface's.
            let edge = IosDeviceScreenEdge::new(ScreenEdges::starting_at(self.panel_point(event.point())));
            *locked(&self.pointer_contact) = Some(PointerContact { gesture_id: event.gesture_id.clone(), edge, point });
            edge
        } else {
            let mut contact = locked(&self.pointer_contact);
            match contact.as_mut().filter(|contact| contact.gesture_id == event.gesture_id) {
                Some(current) => {
                    let edge = current.edge;
                    current.point = point;
                    if event.is_final() {
                        *contact = None;
                    }
                    edge
                }
                None => IosDeviceScreenEdge::None,
            }
        };
        let sent = if edge == IosDeviceScreenEdge::None {
            let touch = match phase {
                InteractivePointerPhase::Began => IosDeviceTouchPhase::Down,
                InteractivePointerPhase::Moved => IosDeviceTouchPhase::Move,
                InteractivePointerPhase::Ended => IosDeviceTouchPhase::Up,
                InteractivePointerPhase::Cancelled => IosDeviceTouchPhase::Cancel,
            };
            self.generation.touch(touch, point).await
        } else {
            let digitizer = match phase {
                InteractivePointerPhase::Began => IosDeviceDigitizerPhase::Start,
                InteractivePointerPhase::Moved => IosDeviceDigitizerPhase::Move,
                InteractivePointerPhase::Ended | InteractivePointerPhase::Cancelled => IosDeviceDigitizerPhase::End,
            };
            self.generation.digitizer(digitizer, point, edge).await
        };
        match sent {
            Ok(()) => Ok(()),
            // No finger was down (the gesture never began, or an earlier phase already released
            // it).
            Err(IosDeviceInputFailure::Rejected(message))
                if phase == InteractivePointerPhase::Cancelled && edge == IosDeviceScreenEdge::None =>
            {
                LOG.debug(
                    "physical device pointer cancel with no finger down",
                    &[
                        ("device", LogValue::id(&self.udid)),
                        ("gesture", LogValue::id(&event.gesture_id)),
                        ("detail", LogValue::private(&message)),
                    ],
                );
                Ok(())
            }
            Err(failure) => Err(self.input_failure(failure, 0, &pointer_context(&event))),
        }
    }

    async fn perform_hardware_button(&self, button: HardwareButton, phase: HardwareButtonPhase) -> TrailResult<()> {
        self.admit_input()?;
        let usage = button_usage(button)?;
        let context = vec![TrailErrorDetail::new("button", button.as_str())];
        let mut sender = IosDeviceEdgeSender::new(self, context);
        let edge = if phase == HardwareButtonPhase::Down { IosDeviceInputEdge::Down } else { IosDeviceInputEdge::Up };
        let sent = sender.send(IosDeviceControl::Button(usage), edge).await;
        // The release is the caller's next call.
        sender.leave_held();
        sent
    }
}
