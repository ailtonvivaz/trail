use super::Connection;
use std::{sync::Arc, time::Duration};

use async_trait::async_trait;
use tokio_util::sync::CancellationToken;
use trail_base::{SharedClock, TrailError, TrailErrorCode, TrailResult, monotonic_deadline};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    ElementCoverage, ElementGrounding, ElementObservationConnection, GroundedElement, HardwareButton,
    HardwareButtonPhase, InputConnection, InputResolution, InputResolutionMethod, InteractivePointerEvent,
    InteractivePointerPhase as Phase, NormalizedPoint, PerformedTouch, PhysicalInputAction as Physical,
    PlatformActionResult, PlatformElementInputAction as Element, PlatformInputAction as Action,
    PlatformInputActionRequest, PlatformPerceptionNode, TapHitTest,
};

use crate::{Feature, Gesture, InstanceControl, Obstruction, Surface, disconnected, unavailable, uncertain};

static LOG: Logger = Logger::new(Area::Runtime, "instance-input");

fn not_actionable() -> TrailError {
    TrailError::new(
        TrailErrorCode::TargetNotActionable,
        "The app control changed or is not actionable. Read the screen again.",
    )
}

/// The grounded control in a fresh observation, only when exactly one still reads the same in the same place.
fn current<'a>(surface: &'a Surface, element: &GroundedElement) -> Option<(usize, &'a PlatformPerceptionNode)> {
    let signature = &element.signature;
    let mut matches = surface.observation.nodes.iter().enumerate().filter(|(_, node)| {
        node.role == signature.role
            && node.frame_in_screen_points == signature.frame_in_screen_points
            && node.platform_role == signature.platform_role
            && node.accessibility_identifier == signature.accessibility_identifier
            && node.label == signature.label
            && node.value == signature.value
    });
    let found = matches.next()?;
    matches.next().is_none().then_some(found)
}

fn coverage(surface: &Surface, element: &GroundedElement) -> Option<ElementCoverage> {
    let obstructions = surface.obstructions.as_ref()?;
    // It moved or changed since it was read: the next read tells.
    let Some((index, _)) = current(surface, element) else { return Some(ElementCoverage::Unconfirmed) };
    Some(match obstructions.get(&index) {
        None => ElementCoverage::Clear,
        Some(Obstruction::Covered) => ElementCoverage::Covered { cause: COVER.to_owned() },
        Some(Obstruction::Moving) => ElementCoverage::Unconfirmed,
    })
}

/// The engine says that something else takes the touch, not what.
const COVER: &str = "Another element";

/// Do not apply an old grounding to a moved or covered control. Use the geometry of the fresh
/// observation and let the engine fence the final dispatch with its own revision.
fn checked_point(surface: &Surface, element: &GroundedElement) -> TrailResult<NormalizedPoint> {
    let observation = &surface.observation;
    let frame = element.signature.frame_in_screen_points;
    let (index, current) = current(surface, element).ok_or_else(not_actionable)?;
    if observation.truncated || !element.enabled || !current.enabled || frame.is_empty() {
        return Err(not_actionable());
    }
    match surface.obstructions.as_ref().and_then(|obstructions| obstructions.get(&index)) {
        Some(Obstruction::Covered) => {
            return Err(TapHitTest::covered_error(COVER, &element.element_id, None, Vec::new()));
        }
        Some(Obstruction::Moving) => return Err(not_actionable()),
        None => {}
    }
    let (x, y) = current
        .activation_point_in_screen_points
        .map(|p| (p.x, p.y))
        .unwrap_or((frame.x + frame.width * 0.5, frame.y + frame.height * 0.5));
    let viewport = observation.geometry.viewport_in_screen_points;
    let point = NormalizedPoint::new((x - viewport.x) / viewport.width, (y - viewport.y) / viewport.height)
        .map_err(|_| not_actionable())?;
    if point.x >= 1.0 || point.y >= 1.0 {
        return Err(not_actionable());
    }
    Ok(point)
}

/// The engine refused the touch before sending it: the app drew since the screen was read.
fn refused_untouched(error: &TrailError) -> bool {
    error.code == TrailErrorCode::TargetNotActionable
        && matches!(error.detail_value("reason"), Some("android_revision_changed" | "instance_target_changed"))
}

/// Taps an element the app may redraw at any moment, as one does while it starts. A refused touch never
/// reached the app, so read the screen again and tap if the element is still there, in the same place.
async fn tap_element(
    control: &dyn InstanceControl,
    clock: &SharedClock,
    mut surface: Surface,
    element: &GroundedElement,
    point: NormalizedPoint,
) -> TrailResult<()> {
    let deadline = monotonic_deadline(Duration::from_secs(1), clock.now());
    loop {
        let error = match control.tap(&surface, point).await {
            Err(error) if refused_untouched(&error) && clock.now() < deadline => error,
            result => return result,
        };
        clock.sleep_for(Duration::from_millis(20)).await;
        let next = control.tree().await?;
        if next.observation.application_id != surface.observation.application_id
            || next.observation.geometry != surface.observation.geometry
            || checked_point(&next, element)? != point
        {
            return Err(error);
        }
        surface = next;
    }
}

#[async_trait]
impl ElementObservationConnection for Connection {
    async fn element_coverage(&self, grounding: &GroundedElement) -> TrailResult<Option<ElementCoverage>> {
        let surface = self.control.tree().await?;
        self.require_app(&surface.observation.application_id)?;
        Ok(coverage(&surface, grounding))
    }
}

#[async_trait]
impl InputConnection for Connection {
    fn element_grounding(&self) -> ElementGrounding {
        ElementGrounding::Runtime
    }

    async fn perform_interactive_pointer(&self, event: trail_runtime::InteractivePointerEvent) -> TrailResult<()> {
        self.ready()?;
        if event.contacts.len() != 1 {
            return Err(unavailable("instance_multiple_contacts"));
        }
        let finished = matches!(event.contacts[0].phase, Phase::Ended | Phase::Cancelled);
        self.control.pointer(event).await?;
        if finished {
            self.touched().await;
        }
        Ok(())
    }

    async fn perform_hardware_button(&self, button: HardwareButton, phase: HardwareButtonPhase) -> TrailResult<()> {
        self.require_button(button)?;
        // The Android app accepts a complete click. Pair mirror edges within this Session.
        let now = self.clock.now();
        let start = {
            let mut held = self.held_buttons.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            match phase {
                HardwareButtonPhase::Down => {
                    held.entry(button).or_insert(now);
                    return Ok(());
                }
                HardwareButtonPhase::Up => held.remove(&button),
            }
        };
        if let Some(start) = start {
            self.control.press_button(button, now.saturating_sub(start) / 1_000_000).await?;
            self.events.input();
        }
        Ok(())
    }

    async fn perform_input(&self, request: PlatformInputActionRequest) -> TrailResult<PlatformActionResult> {
        self.ready()?;
        let start = self.clock.now();
        // These commands have no screen coordinate to resolve.
        match &request.action {
            Action::Physical(Physical::TypeFocused { text }) => {
                self.control.type_focused(text).await?;
                self.events.input();
            }
            Action::Physical(Physical::Back { .. }) => {
                self.require_feature(Feature::Back)?;
                match self.control.back().await? {
                    trail_runtime::ApplicationSurface::Home => self.events.activity(true),
                    trail_runtime::ApplicationSurface::Application(app) => {
                        self.require_app(&app)?;
                        self.events.activity(false);
                    }
                    _ => return Err(super::super::uncertain()),
                }
            }
            Action::Physical(Physical::PressButton { button, hold }) => {
                self.require_button(*button)?;
                self.control.press_button(*button, hold.milliseconds).await?;
                self.events.input();
            }
            _ => return self.dispatch_on_surface(request, start).await,
        }
        Ok(PlatformActionResult {
            resolution: None,
            resolution_nanoseconds: 0,
            dispatch_nanoseconds: self.clock.now().saturating_sub(start),
            touches: vec![],
        })
    }
}

impl Connection {
    fn require_button(&self, button: HardwareButton) -> TrailResult<()> {
        self.ready()?;
        if !matches!(button, HardwareButton::VolumeUp | HardwareButton::VolumeDown | HardwareButton::CameraControl) {
            return Err(unavailable("press_button"));
        }
        if self.control.supports(Feature::AppButtons) { Ok(()) } else { Err(unavailable("press_button")) }
    }

    async fn dispatch_on_surface(
        &self,
        request: PlatformInputActionRequest,
        start: u64,
    ) -> TrailResult<PlatformActionResult> {
        if let Action::Element(action) = &request.action {
            self.require_front(action.application_id())?;
        }
        let surface = self.control.tree().await?;
        self.require_app(&surface.observation.application_id)?;
        self.geometry.record(surface.observation.geometry);
        let mut resolution = InputResolution::new(InputResolutionMethod::ExplicitPoint);
        let mut edit = None;
        let mut tapped = None;
        let physical = match request.action {
            Action::Physical(action) => action,
            Action::Element(action) => {
                let element = request.grounding.as_deref().ok_or_else(not_actionable)?;
                let point = checked_point(&surface, element)?;
                resolution.method = InputResolutionMethod::LiveResolvedPoint;
                resolution.frame_in_screen_points = Some(element.signature.frame_in_screen_points);
                resolution.target = Some(action.target().clone());
                let replace = matches!(action, Element::Fill { .. });
                match action {
                    Element::Tap { .. } => {
                        tapped = Some(element);
                        Physical::Tap { point }
                    }
                    Element::DoubleTap { .. } => Physical::DoubleTap { point },
                    Element::LongPress { duration, .. } => Physical::LongPress { point, duration },
                    Element::Type { text, .. } | Element::Fill { text, .. } => {
                        self.require_feature(if replace { Feature::Replace } else { Feature::Edit })?;
                        self.control.validate_text(&text, replace)?;
                        edit = Some((text, replace));
                        Physical::Tap { point }
                    }
                }
            }
        };
        let geometry = surface.observation.geometry;
        let viewport = geometry.viewport_in_screen_points;
        let mut touches = PerformedTouch::from_action(&physical, 0).into_iter().collect::<Vec<_>>();
        let planned = match physical {
            Physical::Tap { point } => {
                resolution.point = Some(point);
                None
            }
            Physical::DoubleTap { point } => {
                resolution.point = Some(point);
                Some((Feature::DoubleTap, Gesture::DoubleTap(point)))
            }
            Physical::LongPress { point, duration } => {
                resolution.point = Some(point);
                Some((Feature::Hold, Gesture::Hold(point, duration.milliseconds)))
            }
            Physical::Swipe { from, to, duration } => {
                resolution.point = Some(from);
                resolution.end_point = Some(to);
                Some((Feature::Swipe, Gesture::Swipe(from, to, duration.milliseconds)))
            }
            Physical::Drag { from, to, .. } => {
                self.require_feature(Feature::Drag)?;
                resolution.point = Some(from);
                resolution.end_point = Some(to);
                None
            }
            Physical::MultiTouch(ref gesture) => {
                let plan = gesture.plan(viewport.width / viewport.height)?;
                touches = gesture.performed_touches(&plan, 0);
                Some((Feature::MultiTouch, Gesture::Multi(plan)))
            }
            Physical::PressKey { key, ref modifiers } => Some((Feature::Key, Gesture::Key(key, modifiers.clone()))),
            Physical::Home => Some((Feature::Home, Gesture::Home)),
            Physical::Shake => Some((Feature::Shake, Gesture::Shake)),
            _ => return Err(unavailable("instance_input_unsupported")),
        };
        let background = matches!(physical, Physical::Home);
        let dispatch = self.clock.now();
        if let Some((feature, gesture)) = planned {
            self.require_feature(feature)?;
            self.control.clone().gesture(surface, gesture).await?;
        } else if let Physical::Drag { from, to, hold_duration, move_duration } = physical {
            let drag = Drag {
                id: request.action_id,
                control: self.control.clone(),
                clock: self.clock.clone(),
                from,
                to,
                hold_ms: hold_duration.milliseconds,
                move_ms: move_duration.milliseconds,
            };
            drag.play(self.closed.child_token()).await?;
        } else if let Physical::Tap { point } = physical {
            if let Some((text, replace)) = edit {
                self.control.edit_at(&surface, point, &text, replace).await?;
            } else if let Some(element) = tapped {
                tap_element(&*self.control, &self.clock, surface, element, point).await?;
            } else {
                self.control.tap(&surface, point).await?;
            }
        } else {
            return Err(unavailable("instance_input_unsupported"));
        }
        if background {
            self.events.activity(true);
        } else {
            self.touched().await;
        }
        resolution.geometry = Some(geometry);
        Ok(PlatformActionResult {
            resolution: (!touches.is_empty()).then_some(resolution),
            resolution_nanoseconds: dispatch.saturating_sub(start),
            dispatch_nanoseconds: self.clock.now().saturating_sub(dispatch),
            touches,
        })
    }
}

impl Connection {
    pub(crate) fn require_feature(&self, feature: Feature) -> TrailResult<()> {
        self.ready()?;
        if self.control.supports(feature) { Ok(()) } else { Err(unavailable(feature.operations()[0])) }
    }
}

/// A drag holds the first point before it moves. Drive that contact through the same
/// stream as the Desktop and cancel it even when the caller drops the operation.
struct Drag {
    id: String,
    control: Arc<dyn InstanceControl>,
    clock: SharedClock,
    from: NormalizedPoint,
    to: NormalizedPoint,
    hold_ms: u64,
    move_ms: u64,
}

impl Drag {
    async fn send(&self, sequence: u64, phase: Phase, point: NormalizedPoint) -> TrailResult<()> {
        self.control.pointer(InteractivePointerEvent::together(&self.id, sequence, phase, &[point])?).await
    }

    async fn play(self, cancel: CancellationToken) -> TrailResult<()> {
        let _guard = cancel.clone().drop_guard();
        tokio::spawn(async move {
            if cancel.is_cancelled() {
                return Err(disconnected());
            }
            self.send(1, Phase::Began, self.from).await?;
            let mut sequence = 2;
            let mut position = self.from;
            let result = self.move_contact(&cancel, &mut sequence, &mut position).await;
            if result.is_err()
                && let Err(error) = self.send(sequence + 1, Phase::Cancelled, position).await
            {
                LOG.debug("Drag cancellation failed", &[("error.code", LogValue::public(error.code))]);
            }
            result
        })
        .await
        .map_err(|_| uncertain())?
    }

    async fn move_contact(
        &self,
        cancel: &CancellationToken,
        sequence: &mut u64,
        position: &mut NormalizedPoint,
    ) -> TrailResult<()> {
        let begin = self.clock.now().saturating_add(self.hold_ms * 1_000_000);
        let mut elapsed = 0;
        loop {
            let at = begin.saturating_add(elapsed * 1_000_000);
            tokio::select! {
                biased;
                _ = cancel.cancelled() => return Err(disconnected()),
                _ = self.clock.sleep_until(at) => {}
            }
            elapsed = (self.clock.now().saturating_sub(begin) / 1_000_000).max(elapsed).min(self.move_ms);
            let fraction = if self.move_ms == 0 { 1.0 } else { elapsed as f64 / self.move_ms as f64 };
            *position = NormalizedPoint::new(
                self.from.x + (self.to.x - self.from.x) * fraction,
                self.from.y + (self.to.y - self.from.y) * fraction,
            )?;
            self.send(*sequence, Phase::Moved, *position).await?;
            *sequence += 1;
            if elapsed == self.move_ms {
                break;
            }
            elapsed = (elapsed + 16).min(self.move_ms);
        }
        self.send(*sequence, Phase::Ended, self.to).await
    }
}

impl Connection {
    /// A touch on the engine's home screen can bring the app back without a launch.
    async fn touched(&self) {
        if self.events.background.load(std::sync::atomic::Ordering::Acquire)
            && self.control.supports(Feature::HomeScreen)
        {
            match self.control.front().await {
                Ok(front) => return self.events.activity(front == trail_runtime::ApplicationSurface::Home),
                Err(error) => {
                    LOG.debug(
                        "The app in front is unknown after a touch",
                        &[("error.code", LogValue::public(error.code))],
                    );
                }
            }
        }
        self.events.input();
    }
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};
    use trail_runtime::{ElementSignature, PerceptionRole, PlatformPerceptionObservation, ScreenGeometry, ScreenRect};

    fn row(obstructions: Option<Vec<(usize, Obstruction)>>) -> (Surface, GroundedElement) {
        let geometry =
            ScreenGeometry::new(ScreenRect::new(0., 0., 400., 800.).unwrap(), None, 2., None, None, None).unwrap();
        let frame = ScreenRect::new(0., 740., 400., 50.).unwrap();
        let mut node = PlatformPerceptionNode::new(0, None, PerceptionRole::Button, "button", frame, true);
        node.accessibility_identifier = Some("item.20".to_owned());
        let element = GroundedElement {
            element_id: "e1".to_owned(),
            signature: ElementSignature {
                role: node.role,
                platform_role: node.platform_role.clone(),
                accessibility_identifier: node.accessibility_identifier.clone(),
                label: None,
                value: None,
                frame_in_screen_points: frame,
            },
            activation_point_in_screen_points: None,
            enabled: true,
            focused: None,
            placeholder: None,
            descendants: Vec::new(),
            ancestors: Vec::new(),
            keyboard_shown: None,
            accessibility_hint: None,
        };
        let observation = PlatformPerceptionObservation::new("com.example.app", geometry, vec![node]);
        let obstructions = obstructions.map(|nodes| nodes.into_iter().collect());
        (Surface { observation, revision: 1, obstructions }, element)
    }

    /// A list scrolls a covered row into the clear, but gives up on a disabled one.
    #[test]
    fn a_control_out_of_reach_says_why_and_never_gets_the_touch() {
        let judge = |obstructions| {
            let (surface, element) = row(obstructions);
            let refusal = checked_point(&surface, &element).err();
            (coverage(&surface, &element), refusal.map(|e| e.detail_value("reason").map(str::to_owned)))
        };
        let covered = ElementCoverage::Covered { cause: COVER.to_owned() };
        assert_eq!(
            judge(Some(vec![(0, Obstruction::Covered)])),
            (Some(covered), Some(Some("target_covered".to_owned())))
        );
        assert_eq!(judge(Some(vec![(0, Obstruction::Moving)])), (Some(ElementCoverage::Unconfirmed), Some(None)));
        assert_eq!(judge(Some(vec![])), (Some(ElementCoverage::Clear), None));
        assert_eq!(judge(None), (None, None));

        let (surface, mut element) = row(Some(vec![]));
        element.signature.frame_in_screen_points = ScreenRect::new(0., 600., 400., 50.).unwrap();
        assert_eq!(coverage(&surface, &element), Some(ElementCoverage::Unconfirmed));
    }

    /// Redraws before each of the first touches, which the engine refuses; `moves` also moves the button.
    struct Redrawing {
        refusals: AtomicU64,
        moves: bool,
        touches: AtomicU64,
    }

    #[async_trait]
    impl InstanceControl for Redrawing {
        fn ended(&self) -> CancellationToken {
            CancellationToken::new()
        }
        async fn geometry(&self) -> TrailResult<ScreenGeometry> {
            unreachable!()
        }
        async fn tree(&self) -> TrailResult<Surface> {
            let (mut surface, _) = row(None);
            if self.moves {
                surface.observation.nodes[0].frame_in_screen_points = ScreenRect::new(0., 600., 400., 50.)?;
            }
            Ok(surface)
        }
        async fn screenshot(&self) -> TrailResult<crate::VerifiedCapture> {
            unreachable!()
        }
        async fn tap(&self, _: &Surface, _: NormalizedPoint) -> TrailResult<()> {
            if self.refusals.load(Ordering::SeqCst) > 0 {
                self.refusals.fetch_sub(1, Ordering::SeqCst);
                return Err(not_actionable().detail("reason", "android_revision_changed"));
            }
            self.touches.fetch_add(1, Ordering::SeqCst);
            Ok(())
        }
        async fn discard(&self) -> TrailResult<()> {
            unreachable!()
        }
    }

    #[tokio::test]
    async fn a_tap_refused_by_a_redraw_goes_again_only_while_the_element_stays() {
        for (moves, touches) in [(false, 1), (true, 0)] {
            let app = Redrawing { refusals: AtomicU64::new(2), moves, touches: AtomicU64::new(0) };
            let (surface, element) = row(None);
            let point = checked_point(&surface, &element).unwrap();
            let clock: SharedClock = Arc::new(trail_base::ContinuousRuntimeClock);
            let result = tap_element(&app, &clock, surface, &element, point).await;
            assert_eq!(result.is_ok(), !moves);
            assert_eq!(app.touches.load(Ordering::SeqCst), touches);
        }
    }
}
