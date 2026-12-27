//! Actions on an element the Runtime grounded: refused when nothing honest can be tapped, then
//! dispatched at the element's activation point; a fill writes the value through accessibility.

use std::collections::HashSet;
use std::time::Duration;

use trail_base::{TrailError, TrailErrorCode, TrailErrorDetail, TrailResult};
use trail_ios_device_accessibility::{
    AxpAttribute, AxpRequestType, AxpTranslationObject, AxpTranslatorRequest, IosDeviceAccessibilityReader,
    IosDeviceAxElement, IosDeviceAxError, IosDeviceAxNode, IosDeviceAxWalk, IosDeviceAxWalkLimits,
    IosDeviceVoiceOverObservation, KeyedArchiveEntry, KeyedArchiveValue,
};
use trail_ios_shared::{IosAccessibilityTextFocus, IosFieldEditor, IosFocusMiss};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    GroundedElement, InputKey, InputResolution, InputResolutionMethod, NormalizedPoint, PerceptionRole, PerformedTouch,
    PerformedTouchLog, PhysicalInputAction, PlatformActionResult, PlatformElementInputAction,
    PlatformInputActionRequest, ScreenGeometry, ScreenPoint, TapHitTest, TapHitVerdict,
};

use super::element_access::{IosDeviceElementReading, IosDeviceElementSpace};
use super::{IosDeviceSessionConnection, LOG, locked};

/// How long a tapped field is asked alone whether it took focus, before the whole tree is read to
/// find where focus went.
const FOCUS_ON_ITS_WAY: Duration = Duration::from_secs(2);

static HIT_TEST_LOG: Logger = Logger::new(Area::Ios, "device-hit-test");

fn offscreen(grounding: &GroundedElement, geometry: &ScreenGeometry, action_id: &str) -> TrailError {
    let Some((x, y)) = IosDeviceSessionConnection::element_position(grounding, geometry) else {
        let cause =
            if grounding.signature.frame_in_screen_points.is_empty() { "zero_size" } else { "no_activation_point" };
        return TapHitTest::not_hittable_error(
            cause,
            "The element exposes no point to tap, so there is nowhere honest to tap.",
            &grounding.element_id,
            Some(action_id),
            Vec::new(),
        );
    };
    // The point lies outside the screen (or the frame does not meet it): the element is partly or
    // wholly off screen.
    TapHitTest::not_hittable_error(
        "offscreen",
        format!(
            "The element's activation point is off screen (x={x:.3}, y={y:.3}); scroll it into view and ask again."
        ),
        &grounding.element_id,
        Some(action_id),
        vec![TrailErrorDetail::new("x", format!("{x:.3}")), TrailErrorDetail::new("y", format!("{y:.3}"))],
    )
}

impl IosDeviceSessionConnection {
    pub(super) async fn perform_element_input(
        &self,
        action: &PlatformElementInputAction,
        request: &PlatformInputActionRequest,
    ) -> TrailResult<PlatformActionResult> {
        // The Runtime grounds every element action for this provider; an ungrounded one would have
        // to be resolved again here, on a read nobody showed the caller.
        let Some(grounding) = request.grounding.as_deref() else {
            return Err(TrailError::new(
                TrailErrorCode::Internal,
                "iOS element input arrived without the element the Runtime grounded.",
            )
            .detail("actionId", request.action_id.as_str()));
        };
        let action_id = request.action_id.as_str();
        let resolution_started = self.clock.now();
        let refused = |code, message: &str, reason: &str| {
            TrailError::new(code, message)
                .detail("actionId", action_id)
                .detail("elementId", grounding.element_id.as_str())
                .detail("reason", reason)
        };
        if !grounding.enabled {
            return Err(TapHitTest::not_hittable_error(
                "disabled",
                "The element is disabled, so there is nothing to activate.",
                &grounding.element_id,
                Some(action_id),
                Vec::new(),
            ));
        }
        // On iOS 26 a host touch bypasses VoiceOver and reaches the app, so there is nothing to
        // refuse: the receipt's screen reader state carries the notice.
        if matches!(action, PlatformElementInputAction::Fill { .. })
            && self.voice_over_reads_host_touch
            && self.voice_over_is_on().await
        {
            return Err(refused(
                TrailErrorCode::InputUnsupported,
                "VoiceOver is on: filling a field through it is not supported. Turn VoiceOver off \
                 (trail screen-reader off), or drive it with trail screen-reader.",
                "screen_reader_active",
            ));
        }
        let Some(space) = self.element_space(Some(action.application_id())).await? else {
            return Err(refused(
                TrailErrorCode::CapabilityUnavailable,
                "The orientation of the app's screen could not be read, so nothing was tapped. Ask again.",
                "ui_orientation_unknown",
            )
            .retryable(true));
        };
        let geometry = space.geometry()?;
        let point = Self::element_point(grounding, &geometry);
        let (Some(point), Some(ui_point)) = (point, Self::element_ui_point(grounding)) else {
            return Err(offscreen(grounding, &geometry, action_id));
        };
        self.require_uncovered(grounding, ui_point, &space, action_id).await?;
        let mut resolution = InputResolution::new(InputResolutionMethod::LiveResolvedPoint);
        resolution.target = Some(action.target().clone());
        resolution.point = Some(point);
        resolution.frame_in_screen_points = Some(grounding.signature.frame_in_screen_points);
        resolution.geometry = Some(geometry);
        let resolution_nanoseconds = self.clock.now().wrapping_sub(resolution_started);

        let dispatch_started = self.clock.now();
        let mut log = PerformedTouchLog::new(dispatch_started);
        match action {
            PlatformElementInputAction::Tap { .. } => {
                self.touch_element(&|point| PhysicalInputAction::Tap { point }, point, &space, action_id, &mut log)
                    .await?;
            }
            PlatformElementInputAction::DoubleTap { .. } => {
                let double = |point| PhysicalInputAction::DoubleTap { point };
                self.touch_element(&double, point, &space, action_id, &mut log).await?;
            }
            PlatformElementInputAction::LongPress { duration, .. } => {
                let duration = *duration;
                let press = move |point| PhysicalInputAction::LongPress { point, duration };
                self.touch_element(&press, point, &space, action_id, &mut log).await?;
            }
            PlatformElementInputAction::Type { .. } => return Err(IosFieldEditor::unsupported_insertion()),
            PlatformElementInputAction::Fill { application_id, target, text } => {
                let editor = IosFieldEditor::new(target, grounding)?;
                if editor.role == PerceptionRole::SecureTextField {
                    return Err(IosFieldEditor::unsupported());
                }
                let hit_point = self.hit_test_point(ui_point.x, ui_point.y, &space);
                let field = self
                    .field_at(hit_point, &editor, grounding, application_id)
                    .await?
                    .ok_or_else(|| IosFieldEditor::unidentified_because(Some(IosFocusMiss::PointOnAnotherElement)))?;
                // Tapping a field already being edited opens the edit menu, and for seconds the
                // app answers accessibility too slowly for its focus to be read.
                if !IosAccessibilityTextFocus::is_editing(Some(field.traits)) {
                    let tap = |point| PhysicalInputAction::Tap { point };
                    self.touch_element(&tap, point, &space, action_id, &mut log).await?;
                }
                let written = self.replace_value(text, &editor, field.object, application_id).await?;
                if editor.role == PerceptionRole::TextArea {
                    self.tell_the_app(&written, field.object, action_id).await?;
                }
            }
        }
        Ok(PlatformActionResult {
            resolution: Some(resolution),
            resolution_nanoseconds,
            dispatch_nanoseconds: self.clock.now().wrapping_sub(dispatch_started),
            touches: log.touches,
        })
    }

    /// The requested field, from what answers a hit test at its point. A field of several lines sits
    /// in a nameless wrapper of its own size, and that one answers: the field is then the one the
    /// tree lists, if it is still where the Runtime found it.
    async fn field_at(
        &self,
        (x, y): (f64, f64),
        editor: &IosFieldEditor,
        grounding: &GroundedElement,
        application_id: &str,
    ) -> TrailResult<Option<IosDeviceAxNode>> {
        let requested =
            |node: &IosDeviceAxNode| editor.matches(&IosDeviceElementReading::candidate(node), Some(node.traits));
        let Some(hit) = self.hit_test_occupant(x, y).await? else { return Ok(None) };
        if requested(&hit) {
            return Ok(Some(hit));
        }
        let wrapped = IosDeviceElementReading::signature(&hit).is_some_and(|hit| hit.is_nameless_wrapper());
        let listed = locked(&self.tree_outline).named(&editor.identifier, application_id);
        let Some(object) = listed.filter(|_| wrapped) else { return Ok(None) };
        let (remote_ax, _) = self.require_readable_accessibility().await?;
        let field = remote_ax
            .with_reader(|reader| async move { reader.node(object, None, 0).await })
            .await
            .map_err(|error| self.accessibility_error(error))?
            .map(|read| read.node);
        let found = grounding.signature.frame_in_screen_points;
        let in_place = |field: &IosDeviceAxNode| {
            IosDeviceElementReading::signature(field)
                .is_some_and(|now| !TapHitTest::moved(&found, &now.frame_in_screen_points))
        };
        Ok(field.filter(|field| in_place(field) && requested(field)))
    }

    async fn require_uncovered(
        &self,
        grounding: &GroundedElement,
        point: ScreenPoint,
        space: &IosDeviceElementSpace,
        action_id: &str,
    ) -> TrailResult<()> {
        // A failed hit test already says what to do (device locked, service unresponsive, session
        // closed).
        match self.hit_test_verdict(grounding, point, space).await? {
            TapHitVerdict::Clear => Ok(()),
            TapHitVerdict::UnrelatedOccupant { frame } => {
                HIT_TEST_LOG.debug(
                    "hit-test answered an element that does not hold the touch point; tapping anyway",
                    &[("actionId", LogValue::id(action_id)), ("frame", LogValue::private(format!("{frame:?}")))],
                );
                Ok(())
            }
            TapHitVerdict::Moved { current } => Err(TapHitTest::moved_error(
                &grounding.signature.frame_in_screen_points,
                &current,
                &grounding.element_id,
                Some(action_id),
            )),
            TapHitVerdict::Covered { cause } => {
                Err(TapHitTest::covered_error(&cause, &grounding.element_id, Some(action_id), Vec::new()))
            }
        }
    }

    /// Taps at a point of the interface: already turned into the panel's, so it does not go
    /// through the screen-space conversion again.
    async fn touch_element(
        &self,
        make: &(dyn Fn(NormalizedPoint) -> PhysicalInputAction + Send + Sync),
        point: NormalizedPoint,
        space: &IosDeviceElementSpace,
        action_id: &str,
        log: &mut PerformedTouchLog,
    ) -> TrailResult<()> {
        let panel = space.panel_point_from_ui(point)?;
        let started = self.clock.now();
        let context = vec![TrailErrorDetail::new("actionId", action_id)];
        self.send_panel_touches(&make(panel), false, context).await?;
        if let Some(touch) = PerformedTouch::from_action(&make(point), 0) {
            log.add(vec![touch], started);
        }
        Ok(())
    }

    /// Waits for the field to hold the keyboard, then replaces its value; answers the one it has
    /// now.
    async fn replace_value(
        &self,
        text: &str,
        editor: &IosFieldEditor,
        object: AxpTranslationObject,
        application_id: &str,
    ) -> TrailResult<String> {
        let started = self.clock.now();
        let waited = || Duration::from_nanos(self.clock.now().wrapping_sub(started));
        let path = locked(&self.tree_outline).path_to(object, application_id);
        let mut miss = None;
        loop {
            let (remote_ax, _) = self.require_readable_accessibility().await?;
            let field = remote_ax
                .with_reader(|reader| read_field_path(reader, path.clone()))
                .await
                .map_err(|error| self.accessibility_error(error))?;
            let walk = match field {
                FieldPath::Edited(path) => Some(path),
                // Focus is on its way, or the tree already told where it went.
                FieldPath::NotFocused if waited() < FOCUS_ON_ITS_WAY || miss.is_some() => None,
                FieldPath::NotFocused | FieldPath::Unknown => {
                    let time_budget = IosAccessibilityTextFocus::DEADLINE.saturating_sub(waited());
                    let limits = IosDeviceAxWalkLimits { time_budget, ..IosDeviceAxWalkLimits::default() };
                    Some(self.read_application(application_id, limits, false).await?.walk)
                }
            };
            match walk.as_ref().map(|walk| IosDeviceElementReading::focused_editor(editor, walk)) {
                Some(Ok(node)) if node.object == object => {
                    return remote_ax
                        .with_reader(|reader| {
                            replace_field_value(reader, text.to_owned(), node.clone(), editor.clone())
                        })
                        .await
                        .map_err(|error| self.accessibility_error(error));
                }
                Some(Ok(_)) => return Err(IosFieldEditor::unidentified_because(Some(IosFocusMiss::ObjectChanged))),
                // A tree cut short says less than the whole one before it.
                Some(Err(IosFocusMiss::TreeTruncated)) if miss.is_some() => {}
                Some(Err(found)) => miss = Some(found),
                None => {}
            }
            if waited() >= IosAccessibilityTextFocus::DEADLINE {
                return Err(IosFieldEditor::unidentified_because(miss));
            }
            self.sleep_input(IosAccessibilityTextFocus::POLL).await;
        }
    }

    /// An app hears nothing of a text written through accessibility into a field of several lines:
    /// it keeps the one it had until a key changes the field. One letter goes in and comes out.
    async fn tell_the_app(&self, written: &str, object: AxpTranslationObject, action_id: &str) -> TrailResult<()> {
        let letter = PhysicalInputAction::TypeFocused { text: "x".to_owned() };
        let erase = PhysicalInputAction::PressKey { key: InputKey::DeleteBackward, modifiers: HashSet::new() };
        for (key, erased) in [(letter, false), (erase, true)] {
            let told = async {
                self.run_controls(&key, vec![TrailErrorDetail::new("actionId", action_id)]).await?;
                self.value_becomes(object, |value| (value == written) == erased).await
            };
            match told.await {
                Ok(true) => {}
                Ok(false) => return Err(IosFieldEditor::uncertain()),
                Err(error) => {
                    LOG.debug(
                        "physical device field write could not be told to its app",
                        &[("actionId", LogValue::id(action_id)), ("error", LogValue::error(&error))],
                    );
                    return Err(IosFieldEditor::uncertain());
                }
            }
        }
        Ok(())
    }

    /// Whether the element's value gets there in the time a key may take to show.
    async fn value_becomes(
        &self,
        object: AxpTranslationObject,
        there: impl Fn(&str) -> bool + Send + Sync,
    ) -> TrailResult<bool> {
        let started = self.clock.now();
        loop {
            let (remote_ax, _) = self.require_readable_accessibility().await?;
            let read = remote_ax
                .with_reader(|reader| async move { reader.node(object, None, 0).await })
                .await
                .map_err(|error| self.accessibility_error(error))?;
            if read.is_some_and(|read| there(&read.node.value)) {
                return Ok(true);
            }
            if Duration::from_nanos(self.clock.now().wrapping_sub(started)) >= IosAccessibilityTextFocus::DEADLINE {
                return Ok(false);
            }
            self.sleep_input(IosAccessibilityTextFocus::POLL).await;
        }
    }

    async fn voice_over_is_on(&self) -> bool {
        match IosDeviceVoiceOverObservation::attached(self).current().await {
            Some(enabled) => enabled,
            None => {
                LOG.debug(
                    "VoiceOver state unknown before element input; going ahead",
                    &[("device", LogValue::id(&self.udid))],
                );
                false
            }
        }
    }
}

/// What a field and the elements that hold it say of the keyboard.
enum FieldPath {
    /// The field is being edited, and each element still lists the next one down to it.
    Edited(IosDeviceAxWalk),
    /// The field answers that it has no focus.
    NotFocused,
    /// Only the whole tree tells.
    Unknown,
}

/// Reads the elements of `path`, the application's first and the field last. While the keyboard
/// opens the app takes about a second over each answer, so the whole tree may not arrive in time.
async fn read_field_path(
    reader: IosDeviceAccessibilityReader,
    path: Vec<AxpTranslationObject>,
) -> Result<FieldPath, IosDeviceAxError> {
    let read: Option<Vec<_>> = reader.nodes(&path).await?.into_iter().collect();
    let Some(read) = read else { return Ok(FieldPath::Unknown) };
    let (Some(application), Some(field)) = (read.first(), read.last()) else { return Ok(FieldPath::Unknown) };
    if !IosAccessibilityTextFocus::is_editing(Some(field.node.traits)) {
        return Ok(if field.node.is_focused { FieldPath::Unknown } else { FieldPath::NotFocused });
    }
    let still_held = read.iter().zip(&path[1..]).all(|(holder, held)| holder.children.contains(held));
    // An application that is no longer in front answers as not visible.
    if !still_held || !application.node.is_visible {
        return Ok(FieldPath::Unknown);
    }
    let requests = read.len();
    let in_place = |(depth, element): (usize, IosDeviceAxElement)| IosDeviceAxNode {
        parent_index: depth.checked_sub(1),
        depth,
        ..element.node
    };
    let nodes = read.into_iter().enumerate().map(in_place).collect();
    let foreign_processes = HashSet::new();
    Ok(FieldPath::Edited(IosDeviceAxWalk { nodes, truncation: None, requests, foreign_processes }))
}

async fn replace_field_value(
    reader: IosDeviceAccessibilityReader,
    text: String,
    node: IosDeviceAxNode,
    editor: IosFieldEditor,
) -> Result<String, IosDeviceAxError> {
    let object = node.object;
    let writable = reader
        .requester()
        .request(AxpTranslatorRequest {
            request_type: AxpRequestType::CanSetAttribute,
            attribute: AxpAttribute::Value.raw_value(),
            action: 0,
            object: Some(object),
            parameters: None,
        })
        .await?;
    if !(writable.request_type == AxpRequestType::CanSetAttribute.raw_value()
        && writable.error == 0
        && writable.result.bool_value() == Some(true)
        && writable.object.is_none_or(|answered| answered == object))
    {
        return Err(IosFieldEditor::unsupported().into());
    }
    let editing = |node: &IosDeviceAxNode| {
        node.is_visible
            && (node.is_focused || IosAccessibilityTextFocus::is_editing(Some(node.traits)))
            && editor.matches(&IosDeviceElementReading::candidate(node), Some(node.traits))
    };
    let current = reader.node(object, None, 0).await?.map(|read| read.node);
    let Some(current) = current.filter(|current| editing(current)) else {
        return Err(IosFieldEditor::unidentified_because(Some(IosFocusMiss::FocusLost)).into());
    };
    // From the write on, whatever goes wrong may have changed the field.
    let uncertain = || IosDeviceAxError::from(IosFieldEditor::uncertain());
    let value =
        KeyedArchiveEntry::new(KeyedArchiveValue::String("value".to_owned()), KeyedArchiveValue::String(text.clone()));
    let reply = reader
        .requester()
        .request(AxpTranslatorRequest {
            request_type: AxpRequestType::SetAttribute,
            attribute: AxpAttribute::Value.raw_value(),
            action: 0,
            object: Some(object),
            parameters: Some(KeyedArchiveValue::Dictionary(vec![value])),
        })
        .await
        .map_err(|error| {
            LOG.debug("physical device field write failed", &[("error", LogValue::error(&error))]);
            uncertain()
        })?;
    if !(reply.request_type == AxpRequestType::SetAttribute.raw_value()
        && reply.error == 0
        && reply.object.is_none_or(|answered| answered == object)
        && reply.result.bool_value() != Some(false))
    {
        return Err(uncertain());
    }
    let after = reader.node(object, None, 0).await.map_err(|error| {
        LOG.debug("physical device field could not be read back", &[("error", LogValue::error(&error))]);
        uncertain()
    })?;
    let Some(after) = after.map(|read| read.node).filter(|after| editing(after)) else {
        return Err(uncertain());
    };
    // An empty field answers its placeholder as its value.
    let cleared = text.is_empty() && after.value == after.placeholder;
    if editor.role != PerceptionRole::SecureTextField && after.value == current.value && after.value != text && !cleared
    {
        return Err(uncertain());
    }
    Ok(after.value)
}
