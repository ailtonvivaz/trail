//! Acting on the element the Runtime grounded in the Perception snapshot.

use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{ContinuousRuntimeClock, TrailError, TrailErrorCode, TrailErrorDetail, TrailResult};
use trail_ios_input::{
    IosAccessibilityFieldWriting, IosAccessibilitySurfaceReading, IosDirectedTyping, IosDirectedTypingDevice,
    IosDirectedTypingTiming, IosPointOccupants, IosSimulatorFieldIdentity, IosSimulatorInputPlan,
};
use trail_ios_shared::{IosAccessibilityCandidate, IosAccessibilityElementTargeting, IosFieldEditor, IosFocusMiss};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;
use trail_runtime::{
    ElementCoverage, ElementSignature, ElementTarget, GroundedElement, InputResolution, InputResolutionMethod,
    NormalizedPoint, PerceptionRole, PerformedTouch, PerformedTouchLog, PhysicalInputAction, PlatformActionResult,
    PlatformElementInputAction, ScreenGeometry, ScreenReaderTouch, TapHitTest, TapHitVerdict,
};

use super::{IosSimulatorSessionConnection, locked, now};

/// Between two looks at a screen over the app that may be leaving.
const COVER_READ_INTERVAL: Duration = Duration::from_millis(50);

/// A launch overlay can leave a button in the tree while no element receives the hit at its
/// activation point. Drawn content may legitimately have no hit target.
pub(super) fn missing_hit_coverage(grounding: &GroundedElement) -> ElementCoverage {
    if grounding.signature.role == PerceptionRole::Button {
        ElementCoverage::Unconfirmed
    } else {
        ElementCoverage::Clear
    }
}

/// The screen drawn over the app that a touch on the element would land on. Accessibility does not
/// see such a screen and answers the element under it, or nothing. UIKit answers a plain view as an
/// `AXGroup`, whatever its name; a view that is an accessibility element has another role.
fn screen_over(
    grounding: &GroundedElement,
    occupants: &IosPointOccupants,
    geometry: &ScreenGeometry,
) -> Option<ElementSignature> {
    let recipient = occupants
        .touch_recipient
        .as_ref()
        .filter(|recipient| recipient.role.as_deref() == Some("AXGroup"))
        .and_then(IosAccessibilityElementTargeting::signature)?;
    let touch = TapHitTest::touch_point(grounding)?;
    TapHitTest::is_under_screen(grounding, &recipient, touch, &geometry.viewport_in_screen_points).then_some(recipient)
}

/// Whether the cover may be a view that lets touches through: nothing accessible answers at the
/// point, and the element is not one that refuses a touch for that alone.
fn may_let_through(grounding: &GroundedElement, occupants: &IosPointOccupants) -> bool {
    occupants.element.is_none() && missing_hit_coverage(grounding) == ElementCoverage::Clear
}

fn name_of(occupant: &IosAccessibilityCandidate) -> &str {
    occupant
        .label
        .as_deref()
        .or(occupant.identifier.as_deref())
        .or(occupant.role.as_deref())
        .unwrap_or("an unnamed element")
}

fn action_detail(action_id: &str) -> (&'static str, LogValue) {
    ("actionId", LogValue::id(action_id))
}

impl IosSimulatorSessionConnection {
    /// An element action on the element the Runtime grounded in the Perception snapshot: check that
    /// nothing covers its activation point, then dispatch an ordinary touch there.
    ///
    /// A fill also checks the live accessibility object before and after the edit.
    pub(super) async fn perform_element_action(
        &self,
        action: PlatformElementInputAction,
        action_id: &str,
        grounding: &GroundedElement,
        deadline: Option<u64>,
    ) -> TrailResult<PlatformActionResult> {
        let reader = self.perception_reader()?;
        let resolution_started = now();
        let geometry = self.current_screen_geometry().await?;
        let point = IosAccessibilityElementTargeting::normalized_activation_point(grounding, &geometry)
            .ok_or_else(|| nowhere_to_tap(grounding, &geometry, action_id))?;
        self.require_uncovered(grounding, point, reader.as_ref(), geometry, action_id, deadline).await?;
        let resolution_nanoseconds = now() - resolution_started;

        let mut resolution = InputResolution::new(InputResolutionMethod::LiveResolvedPoint);
        resolution.target = Some(action.target().clone());
        resolution.point = Some(point);
        resolution.frame_in_screen_points =
            IosAccessibilityElementTargeting::candidate(grounding).frame_in_screen_points;
        resolution.geometry = Some(geometry);

        let performed = match action {
            PlatformElementInputAction::Tap { .. } => {
                self.perform_step(PhysicalInputAction::Tap { point }, action_id).await?
            }
            PlatformElementInputAction::DoubleTap { .. } => {
                self.perform_step(PhysicalInputAction::DoubleTap { point }, action_id).await?
            }
            PlatformElementInputAction::LongPress { duration, .. } => {
                self.perform_step(PhysicalInputAction::LongPress { point, duration }, action_id).await?
            }
            PlatformElementInputAction::Type { application_id, target, text } => {
                let field = Field { application_id, target, point, geometry, replacing: false };
                self.type_into(field, &text, grounding, reader, action_id).await?
            }
            PlatformElementInputAction::Fill { application_id, target, text } => {
                let field = Field { application_id, target, point, geometry, replacing: true };
                self.type_into(field, &text, grounding, reader, action_id).await?
            }
        };
        Ok(PlatformActionResult { resolution: Some(resolution), resolution_nanoseconds, ..performed })
    }

    async fn perform_step(&self, step: PhysicalInputAction, action_id: &str) -> TrailResult<PlatformActionResult> {
        let started = now();
        let mut touches = PerformedTouchLog::new(started);
        let result = self.perform_physical_action(step, action_id).await?;
        touches.add(result.touches, started);
        Ok(PlatformActionResult {
            resolution: None,
            resolution_nanoseconds: 0,
            dispatch_nanoseconds: result.dispatch_nanoseconds,
            touches: touches.touches,
        })
    }

    /// Typed by keys, like a person (a fill clears the field the same way first): the app sees
    /// every edit.
    async fn type_into(
        &self,
        field: Field,
        text: &str,
        grounding: &GroundedElement,
        reader: Arc<dyn IosAccessibilitySurfaceReading>,
        action_id: &str,
    ) -> TrailResult<PlatformActionResult> {
        // Refuse text the keyboard cannot type before touching the field.
        IosSimulatorInputPlan::keyboard_plan(text)?;
        let editor = IosFieldEditor::new(&field.target, grounding)?;
        // Selecting a secure field's text by keys is not proven, so it is not cleared blind.
        if field.replacing && editor.role == PerceptionRole::SecureTextField {
            return Err(IosFieldEditor::unsupported());
        }
        let writer = reader.field_writer().ok_or_else(IosFieldEditor::unsupported)?;
        let started = now();
        let at_point = writer.field_at_point(self.udid(), field.geometry, field.point, &editor).await?;
        let identified = now();
        let timing = IosDirectedTypingTiming::new(ContinuousRuntimeClock::shared());
        let mut device = TypingDevice {
            session: self,
            writer,
            field: &field,
            editor: &editor,
            action_id,
            spent: TypingPhases::default(),
        };
        let performed = IosDirectedTyping::perform(text, field.replacing, at_point, &mut device, &timing).await;
        device.spent.log(identified - started, now() - identified, at_point.unfocused, action_id);
        let touches = performed?;
        Ok(PlatformActionResult {
            resolution: None,
            resolution_nanoseconds: 0,
            dispatch_nanoseconds: now() - started,
            touches,
        })
    }

    /// Gives a text field the keyboard: a tap, as a person does. With VoiceOver on a tap only moves
    /// its cursor, so the person double-taps after it: the same here, on the same point (the
    /// simulator activates only when the double tap lands on the element).
    async fn focus_text_field(&self, point: NormalizedPoint, action_id: &str) -> TrailResult<PlatformActionResult> {
        let started = now();
        let mut log = PerformedTouchLog::new(started);
        let tap = self.perform_physical_action(PhysicalInputAction::Tap { point }, action_id).await?;
        log.add(tap.touches, started);
        let mut dispatch_nanoseconds = tap.dispatch_nanoseconds;
        if self.voice_over_is_on() {
            // Apart from the tap, or VoiceOver reads the three as one triple tap.
            tokio::time::sleep(Duration::from_nanos(ScreenReaderTouch::FOCUS_SETTLE_NANOSECONDS)).await;
            let started = now();
            let double = self.perform_physical_action(PhysicalInputAction::DoubleTap { point }, action_id).await?;
            log.add(double.touches, started);
            dispatch_nanoseconds += double.dispatch_nanoseconds;
        }
        Ok(PlatformActionResult {
            resolution: None,
            resolution_nanoseconds: 0,
            dispatch_nanoseconds,
            touches: log.touches,
        })
    }

    /// The accessibility tree has no `isHittable`: a button under the tab bar reports a valid
    /// activation point, and without this the tap lands on the tab bar while the caller is told it
    /// succeeded. A hit-test that fails is a refusal, never a tap in the dark; a point where
    /// nothing accessible answers does not refute the target (a drawn control), so that one goes
    /// ahead and says so in the log.
    async fn require_uncovered(
        &self,
        grounding: &GroundedElement,
        point: NormalizedPoint,
        reader: &dyn IosAccessibilitySurfaceReading,
        geometry: ScreenGeometry,
        action_id: &str,
        deadline: Option<u64>,
    ) -> TrailResult<()> {
        let element_id = &grounding.element_id;
        let occupants = loop {
            let occupants = reader.occupants_at_point(self.udid(), point, geometry).await.map_err(|error| {
                TrailError::new(
                    TrailErrorCode::CapabilityUnavailable,
                    "The element's activation point could not be hit-tested, so nothing was tapped. Ask again.",
                )
                .retryable(true)
                .detail("actionId", action_id)
                .detail("reason", "hit_test_failed")
                .detail("cause", error.code.as_str())
            })?;
            if !self.is_held_by_cover(grounding, &occupants, &geometry, deadline) {
                break occupants;
            }
            if !may_let_through(grounding, &occupants) {
                return Err(TapHitTest::under_screen_error(element_id, Some(action_id)));
            }
            // It leaves, or it grows old and no longer holds the touch.
            tokio::time::sleep(COVER_READ_INTERVAL).await;
        };
        let Some(occupant) = occupants.element else {
            if missing_hit_coverage(grounding) == ElementCoverage::Unconfirmed {
                return Err(TapHitTest::not_hittable_error(
                    "hit_test_empty",
                    "iOS could not confirm a touch target for this button. Wait for the button to become actionable.",
                    element_id,
                    Some(action_id),
                    Vec::new(),
                ));
            }
            LOG.debug(
                "Hit-test found nothing accessible at the activation point; tapping anyway",
                &[action_detail(action_id)],
            );
            return Ok(());
        };
        let signature = IosAccessibilityElementTargeting::signature(&occupant);
        let (Some(signature), Some(touch)) = (signature, TapHitTest::touch_point(grounding)) else {
            LOG.debug("Hit-test occupant or touch point not comparable; tapping anyway", &[action_detail(action_id)]);
            return Ok(());
        };
        let cover = name_of(&occupant);
        match TapHitTest::judge(grounding, &signature, cover, touch, None) {
            TapHitVerdict::Clear => Ok(()),
            TapHitVerdict::UnrelatedOccupant { frame } => {
                LOG.debug(
                    "Hit-test answered an element that does not hold the touch point; tapping anyway",
                    &[
                        action_detail(action_id),
                        ("occupant", LogValue::private(cover)),
                        ("frame", LogValue::private(format!("{frame:?}"))),
                    ],
                );
                Ok(())
            }
            TapHitVerdict::Moved { current } => Err(TapHitTest::moved_error(
                &grounding.signature.frame_in_screen_points,
                &current,
                element_id,
                Some(action_id),
            )),
            TapHitVerdict::Covered { cause } => {
                Err(TapHitTest::covered_error(&cause, element_id, Some(action_id), Vec::new()))
            }
        }
    }

    /// Whether a screen over the app keeps the touch from the element now. One that may let touches
    /// through holds it only for a while ([`trail_runtime::ScreenCoverAge`]).
    fn is_held_by_cover(
        &self,
        grounding: &GroundedElement,
        occupants: &IosPointOccupants,
        geometry: &ScreenGeometry,
        deadline: Option<u64>,
    ) -> bool {
        let mut age = locked(&self.cover_age);
        let Some(cover) = screen_over(grounding, occupants, geometry) else {
            age.clear();
            return false;
        };
        age.holds(&cover, now(), deadline) || !may_let_through(grounding, occupants)
    }

    /// The element wait reads the element on Perception, which on iOS is the host accessibility
    /// tree the tap acts on. The tree has no `isHittable`, so "is it covered" asks the same host
    /// hit-test the tap asks before dispatching.
    pub(super) async fn coverage_of(&self, grounding: &GroundedElement) -> TrailResult<Option<ElementCoverage>> {
        self.require_available()?;
        let Some(reader) = &self.accessibility_surface else { return Ok(None) };
        let geometry = self.current_screen_geometry().await?;
        let Some(point) = IosAccessibilityElementTargeting::normalized_activation_point(grounding, &geometry) else {
            return Ok(None);
        };
        let occupants = reader.occupants_at_point(self.udid(), point, geometry).await?;
        // One that may let touches through does not end a wait: the tap holds for it, within its step.
        if self.is_held_by_cover(grounding, &occupants, &geometry, None) && !may_let_through(grounding, &occupants) {
            return Ok(Some(ElementCoverage::UnderScreen));
        }
        let Some(occupant) = occupants.element else {
            return Ok(Some(missing_hit_coverage(grounding)));
        };
        let signature = IosAccessibilityElementTargeting::signature(&occupant);
        let (Some(signature), Some(touch)) = (signature, TapHitTest::touch_point(grounding)) else {
            LOG.debug("Coverage probe has no comparable signature or touch point; treating it as clear", &[]);
            return Ok(Some(ElementCoverage::Clear));
        };
        // The same rule the tap applies: an answer that does not hold the point refutes nothing.
        let verdict = TapHitTest::judge(grounding, &signature, name_of(&occupant), touch, None);
        Ok(Some(TapHitTest::coverage(&verdict)))
    }
}

/// The text field an element action types into.
struct Field {
    application_id: String,
    target: ElementTarget,
    point: NormalizedPoint,
    geometry: ScreenGeometry,
    replacing: bool,
}

/// Where directed typing spent its time, in nanoseconds: the focus reads, the tap and the keys.
#[derive(Default)]
struct TypingPhases {
    focus_reads: u64,
    focus_read_nanoseconds: u64,
    tap_nanoseconds: u64,
    key_nanoseconds: u64,
}

impl TypingPhases {
    fn log(&self, identity_nanoseconds: u64, total_nanoseconds: u64, unfocused_at_point: bool, action_id: &str) {
        let waited =
            total_nanoseconds.saturating_sub(self.focus_read_nanoseconds + self.tap_nanoseconds + self.key_nanoseconds);
        LOG.debug(
            "directed typing",
            &[
                action_detail(action_id),
                ("identityUs", LogValue::public(identity_nanoseconds / 1_000)),
                ("unfocusedAtPoint", LogValue::public(unfocused_at_point)),
                ("focusReads", LogValue::public(self.focus_reads)),
                ("focusReadUs", LogValue::public(self.focus_read_nanoseconds / 1_000)),
                ("tapUs", LogValue::public(self.tap_nanoseconds / 1_000)),
                ("waitUs", LogValue::public(waited / 1_000)),
                ("keysUs", LogValue::public(self.key_nanoseconds / 1_000)),
            ],
        );
    }
}

/// This Session as directed typing drives it.
struct TypingDevice<'a> {
    session: &'a IosSimulatorSessionConnection,
    writer: &'a dyn IosAccessibilityFieldWriting,
    field: &'a Field,
    editor: &'a IosFieldEditor,
    action_id: &'a str,
    spent: TypingPhases,
}

#[async_trait]
impl IosDirectedTypingDevice for TypingDevice<'_> {
    async fn focused(&mut self) -> TrailResult<Result<IosSimulatorFieldIdentity, IosFocusMiss>> {
        let (udid, field) = (self.session.udid(), self.field);
        let started = now();
        let focused =
            self.writer.focused_field_identity(udid, field.geometry, &field.application_id, self.editor).await;
        self.spent.focus_reads += 1;
        self.spent.focus_read_nanoseconds += now() - started;
        focused
    }

    async fn focus(&mut self) -> TrailResult<Vec<PerformedTouch>> {
        let started = now();
        let focused = self.session.focus_text_field(self.field.point, self.action_id).await;
        self.spent.tap_nanoseconds += now() - started;
        Ok(focused?.touches)
    }

    async fn send(&mut self, action: PhysicalInputAction) -> TrailResult<()> {
        let started = now();
        let sent = self.session.perform_physical_action(action, self.action_id).await.map(|_| ());
        self.spent.key_nanoseconds += now() - started;
        sent
    }
}

fn nowhere_to_tap(grounding: &GroundedElement, geometry: &ScreenGeometry, action_id: &str) -> TrailError {
    let element_id = &grounding.element_id;
    // The point UIKit would tap lies outside the screen (or the frame does not meet it): the
    // element is partly or wholly off screen.
    if let Some((x, y)) = IosAccessibilityElementTargeting::normalized_activation_position(grounding, geometry) {
        return TapHitTest::not_hittable_error(
            "offscreen",
            format!(
                "The element's activation point is off screen (x={x:.3}, y={y:.3}); scroll it into view and ask again."
            ),
            element_id,
            Some(action_id),
            vec![TrailErrorDetail::new("x", format!("{x:.3}")), TrailErrorDetail::new("y", format!("{y:.3}"))],
        );
    }
    let empty = grounding.signature.frame_in_screen_points.is_empty();
    TapHitTest::not_hittable_error(
        if empty { "zero_size" } else { "no_activation_point" },
        "The element exposes no activation point, so there is nowhere honest to tap.",
        element_id,
        Some(action_id),
        Vec::new(),
    )
}

#[cfg(test)]
mod tests {
    use trail_runtime::{ScreenPoint, ScreenRect};

    use super::*;

    #[test]
    fn only_a_plain_view_as_large_as_the_screen_is_a_screen_over_the_element() {
        let viewport = ScreenRect::new(0.0, 0.0, 402.0, 874.0).unwrap();
        let geometry = ScreenGeometry::new(viewport, None, 3.0, None, None, None).unwrap();
        let grounding = GroundedElement {
            element_id: "target".to_owned(),
            signature: ElementSignature {
                role: PerceptionRole::Button,
                platform_role: "AXButton".to_owned(),
                accessibility_identifier: Some("target".to_owned()),
                label: Some("Target".to_owned()),
                value: None,
                frame_in_screen_points: ScreenRect::new(101.0, 412.0, 200.0, 50.0).unwrap(),
            },
            activation_point_in_screen_points: Some(ScreenPoint::new(201.0, 437.0).unwrap()),
            enabled: true,
            focused: None,
            placeholder: None,
            descendants: Vec::new(),
            ancestors: Vec::new(),
            keyboard_shown: None,
            accessibility_hint: None,
        };
        let under = |role: &str, label: Option<&str>| {
            let touch_recipient = Some(IosAccessibilityCandidate {
                role: Some(role.to_owned()),
                label: label.map(str::to_owned),
                frame_in_screen_points: Some(viewport),
                ..IosAccessibilityCandidate::default()
            });
            screen_over(&grounding, &IosPointOccupants { element: None, touch_recipient }, &geometry).is_some()
        };
        // The launch screen and the transition panel, as iOS 27.3 answers them.
        assert!(under("AXGroup", None));
        // The transition panel of React Native with a label and an id.
        assert!(under("AXGroup", Some("Leg 1, From A to B")));
        // A free button over a full-screen map, photo and accessible view, named or not.
        assert!(!under("AXImage", None));
        assert!(!under("AXImage", Some("Photo")));
        assert!(!under("AXGenericElement", Some("Background")));
        assert!(!under("AXGenericElement", None));
        assert_eq!(screen_over(&grounding, &IosPointOccupants::default(), &geometry), None);
        // A free button over, or inside, a full-screen view with a name: iOS answers its text.
        let text = IosAccessibilityCandidate {
            role: Some("AXStaticText".to_owned()),
            label: Some("Target".to_owned()),
            frame_in_screen_points: Some(ScreenRect::new(156.7, 428.3, 88.7, 17.0).unwrap()),
            ..IosAccessibilityCandidate::default()
        };
        let occupants = IosPointOccupants { element: None, touch_recipient: Some(text) };
        assert_eq!(screen_over(&grounding, &occupants, &geometry), None);
    }

    #[test]
    fn only_a_cover_over_a_point_where_nothing_answers_may_let_the_touch_through() {
        let target = |role| GroundedElement {
            element_id: "target".to_owned(),
            signature: ElementSignature {
                role,
                platform_role: "AXGenericElement".to_owned(),
                accessibility_identifier: None,
                label: Some("Target".to_owned()),
                value: None,
                frame_in_screen_points: ScreenRect::new(101.0, 412.0, 200.0, 50.0).unwrap(),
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
        let nothing = IosPointOccupants::default();
        let element = IosPointOccupants { element: Some(IosAccessibilityCandidate::default()), touch_recipient: None };
        assert!(may_let_through(&target(PerceptionRole::Other), &nothing));
        assert!(!may_let_through(&target(PerceptionRole::Button), &nothing));
        assert!(!may_let_through(&target(PerceptionRole::Other), &element));
    }
}
