//! Input actions and their receipts, synchronization, element waits and scrolling.

use super::*;

impl From<NormalizedPoint> for trail_api::NormalizedPoint {
    fn from(source: NormalizedPoint) -> Self {
        Self {
            x: source.x,
            y: source.y,
        }
    }
}

impl From<&ApplicationTarget> for trail_api::ApplicationTarget {
    fn from(source: &ApplicationTarget) -> Self {
        match source {
            ApplicationTarget::Foreground => Self {
                kind: trail_api::ApplicationTargetKind::Foreground,
                identifier: None,
            },
            ApplicationTarget::Identifier(identifier) => Self {
                kind: trail_api::ApplicationTargetKind::Identifier,
                identifier: Some(identifier.clone()),
            },
        }
    }
}

impl From<&ElementQuery> for trail_api::ElementQuery {
    fn from(source: &ElementQuery) -> Self {
        Self {
            value: source.value.clone(),
            label: source.label.clone(),
            accessibility_identifier: source.accessibility_identifier.clone(),
            role: source.role.and_then(|role| wire_value(role.as_str())),
            index: source.index,
            element_id: source.element_id.clone(),
        }
    }
}

impl From<&InputCompletionPolicy> for trail_api::InputCompletionPolicy {
    fn from(source: &InputCompletionPolicy) -> Self {
        Self {
            mode: wire_value(source.mode.as_str())
                .unwrap_or(trail_api::SynchronizationMode::Dispatch),
            signal: wire_value(source.signal.as_str()),
            application_id: source.application_id.clone(),
            timeout_milliseconds: wire_integer(source.timeout_milliseconds),
            poll_interval_milliseconds: wire_integer(source.poll_interval_milliseconds),
            quiet_window_milliseconds: wire_integer(source.quiet_window_milliseconds),
            visual_difference_threshold_permille: Some(i64::from(
                source.visual_difference_threshold_permille,
            )),
        }
    }
}

impl From<&ElementWaitCondition> for trail_api::ElementWaitCondition {
    fn from(source: &ElementWaitCondition) -> Self {
        Self {
            query: (&source.query).into(),
            until: wire_value(source.until.as_str())
                .unwrap_or(trail_api::ElementWaitUntil::Appears),
            text: source.text.clone(),
        }
    }
}

impl From<&ObservationReference> for trail_api::ObservationReference {
    fn from(source: &ObservationReference) -> Self {
        Self {
            snapshot_id: source.snapshot_id.clone(),
            device_id: source.device_id.clone(),
            application_id: source.application_id.clone(),
            session_id: source.session_id.clone(),
            generation: wire_integer(source.generation),
            mutation_sequence: wire_integer(source.mutation_sequence),
            semantic_fingerprint: source.semantic_fingerprint.clone(),
        }
    }
}

impl From<&VisualObservationReference> for trail_api::VisualObservationReference {
    fn from(source: &VisualObservationReference) -> Self {
        Self {
            device_id: source.device_id.clone(),
            session_id: source.session_id.clone(),
            generation: wire_integer(source.generation),
            mutation_sequence: wire_integer(source.mutation_sequence),
            epoch: wire_integer(source.epoch),
            sequence: wire_integer(source.sequence),
            fingerprint: source.fingerprint.clone(),
        }
    }
}

fn wire_input_key(source: InputKey) -> trail_api::InputKey {
    match source {
        InputKey::Return => trail_api::InputKey::Return,
        InputKey::DeleteBackward => trail_api::InputKey::DeleteBackward,
        InputKey::Tab => trail_api::InputKey::Tab,
        InputKey::Escape => trail_api::InputKey::Escape,
        InputKey::Space => trail_api::InputKey::Space,
        InputKey::ArrowUp => trail_api::InputKey::ArrowUp,
        InputKey::ArrowDown => trail_api::InputKey::ArrowDown,
        InputKey::ArrowLeft => trail_api::InputKey::ArrowLeft,
        InputKey::ArrowRight => trail_api::InputKey::ArrowRight,
    }
}

fn wire_modifier(source: InputKeyModifier) -> trail_api::InputKeyModifier {
    match source {
        InputKeyModifier::Shift => trail_api::InputKeyModifier::Shift,
        InputKeyModifier::Control => trail_api::InputKeyModifier::Control,
        InputKeyModifier::Option => trail_api::InputKeyModifier::Option,
        InputKeyModifier::Command => trail_api::InputKeyModifier::Command,
    }
}

impl From<HardwareButton> for trail_api::HardwareButton {
    fn from(source: HardwareButton) -> Self {
        match source {
            HardwareButton::VolumeUp => Self::VolumeUp,
            HardwareButton::VolumeDown => Self::VolumeDown,
            HardwareButton::Power => Self::Power,
            HardwareButton::Action => Self::Action,
            HardwareButton::CameraControl => Self::CameraControl,
        }
    }
}

fn physical() -> String {
    InputScope::Physical.as_str().to_owned()
}

fn element() -> String {
    InputScope::Element.as_str().to_owned()
}

fn kind(kind: InputActionKind) -> String {
    kind.as_str().to_owned()
}

fn wire_duration(duration: InputDuration) -> i64 {
    wire_integer(duration.milliseconds)
}

fn wire_multi_touch(gesture: &MultiTouchGesture) -> trail_api::InputAction {
    use trail_api::InputAction as Wire;
    match gesture {
        MultiTouchGesture::Tap { point, fingers } => {
            Wire::PhysicalTapAction(trail_api::PhysicalTapAction {
                scope: physical(),
                kind: kind(InputActionKind::Tap),
                point: (*point).into(),
                fingers: Some(*fingers),
            })
        }
        MultiTouchGesture::Swipe {
            from,
            to,
            fingers,
            duration,
        } => Wire::PhysicalSwipeAction(trail_api::PhysicalSwipeAction {
            scope: physical(),
            kind: kind(InputActionKind::Swipe),
            from: (*from).into(),
            to: (*to).into(),
            duration_milliseconds: wire_duration(*duration),
            fingers: Some(*fingers),
        }),
        MultiTouchGesture::Pinch {
            center,
            scale,
            degrees,
            fingers,
            duration,
        } => Wire::PhysicalPinchAction(trail_api::PhysicalPinchAction {
            scope: physical(),
            kind: kind(InputActionKind::Pinch),
            center: (*center).into(),
            scale: Some(*scale),
            degrees: Some(*degrees),
            fingers: Some(*fingers),
            duration_milliseconds: wire_duration(*duration),
        }),
        MultiTouchGesture::Paths { from, to, duration } => {
            Wire::PhysicalMultiTouchAction(trail_api::PhysicalMultiTouchAction {
                scope: physical(),
                kind: kind(InputActionKind::MultiTouch),
                from: from.iter().map(|point| (*point).into()).collect(),
                to: to.iter().map(|point| (*point).into()).collect(),
                duration_milliseconds: wire_duration(*duration),
            })
        }
    }
}

fn wire_physical(action: &PhysicalInputAction) -> trail_api::InputAction {
    use trail_api::InputAction as Wire;
    match action {
        PhysicalInputAction::Tap { point } => {
            Wire::PhysicalTapAction(trail_api::PhysicalTapAction {
                scope: physical(),
                kind: kind(InputActionKind::Tap),
                point: (*point).into(),
                fingers: None,
            })
        }
        PhysicalInputAction::DoubleTap { point } => {
            Wire::PhysicalDoubleTapAction(trail_api::PhysicalDoubleTapAction {
                scope: physical(),
                kind: kind(InputActionKind::DoubleTap),
                point: (*point).into(),
            })
        }
        PhysicalInputAction::LongPress { point, duration } => {
            Wire::PhysicalLongPressAction(trail_api::PhysicalLongPressAction {
                scope: physical(),
                kind: kind(InputActionKind::LongPress),
                point: (*point).into(),
                duration_milliseconds: wire_duration(*duration),
            })
        }
        PhysicalInputAction::Swipe { from, to, duration } => {
            Wire::PhysicalSwipeAction(trail_api::PhysicalSwipeAction {
                scope: physical(),
                kind: kind(InputActionKind::Swipe),
                from: (*from).into(),
                to: (*to).into(),
                duration_milliseconds: wire_duration(*duration),
                fingers: None,
            })
        }
        PhysicalInputAction::Drag {
            from,
            to,
            hold_duration,
            move_duration,
        } => Wire::PhysicalDragAction(trail_api::PhysicalDragAction {
            scope: physical(),
            kind: kind(InputActionKind::Drag),
            from: (*from).into(),
            to: (*to).into(),
            hold_duration_milliseconds: wire_duration(*hold_duration),
            duration_milliseconds: wire_duration(*move_duration),
        }),
        PhysicalInputAction::TypeFocused { text } => {
            Wire::PhysicalTypeAction(trail_api::PhysicalTypeAction {
                scope: physical(),
                kind: kind(InputActionKind::Type),
                text: text.clone(),
            })
        }
        PhysicalInputAction::PressKey { key, modifiers } => {
            Wire::PhysicalPressKeyAction(trail_api::PhysicalPressKeyAction {
                scope: physical(),
                kind: kind(InputActionKind::PressKey),
                key: wire_input_key(*key),
                modifiers: (!modifiers.is_empty()).then(|| {
                    InputKeyModifier::ALL
                        .iter()
                        .filter(|modifier| modifiers.contains(modifier))
                        .map(|modifier| wire_modifier(*modifier))
                        .collect()
                }),
            })
        }
        PhysicalInputAction::Home => Wire::PhysicalHomeAction(trail_api::PhysicalHomeAction {
            scope: physical(),
            kind: kind(InputActionKind::Home),
        }),
        PhysicalInputAction::Back { best_effort } => {
            Wire::PhysicalBackAction(trail_api::PhysicalBackAction {
                scope: physical(),
                kind: kind(InputActionKind::Back),
                best_effort: *best_effort,
            })
        }
        PhysicalInputAction::AppSwitcher => {
            Wire::PhysicalAppSwitcherAction(trail_api::PhysicalAppSwitcherAction {
                scope: physical(),
                kind: kind(InputActionKind::AppSwitcher),
            })
        }
        PhysicalInputAction::Shake => Wire::PhysicalShakeAction(trail_api::PhysicalShakeAction {
            scope: physical(),
            kind: kind(InputActionKind::Shake),
        }),
        PhysicalInputAction::PressButton { button, hold } => {
            Wire::PhysicalPressButtonAction(trail_api::PhysicalPressButtonAction {
                scope: physical(),
                kind: kind(InputActionKind::PressButton),
                button: (*button).into(),
                hold_milliseconds: wire_duration(*hold),
            })
        }
        PhysicalInputAction::MultiTouch(gesture) => wire_multi_touch(gesture),
    }
}

fn wire_element_action(action: &ElementInputAction) -> trail_api::InputAction {
    use trail_api::InputAction as Wire;
    let tap = |application: &ApplicationTarget, query: &ElementQuery, fingers| {
        Wire::ElementTapAction(trail_api::ElementTapAction {
            scope: element(),
            kind: kind(InputActionKind::Tap),
            application: application.into(),
            query: query.into(),
            fingers,
        })
    };
    match action {
        ElementInputAction::Tap { application, query } => tap(application, query, None),
        ElementInputAction::MultiTouch {
            application,
            query,
            gesture: ElementMultiTouch::Tap { fingers },
        } => tap(application, query, Some(*fingers)),
        ElementInputAction::MultiTouch {
            application,
            query,
            gesture:
                ElementMultiTouch::Pinch {
                    scale,
                    degrees,
                    fingers,
                    duration,
                },
        } => Wire::ElementPinchAction(trail_api::ElementPinchAction {
            scope: element(),
            kind: kind(InputActionKind::Pinch),
            application: application.into(),
            query: query.into(),
            scale: Some(*scale),
            degrees: Some(*degrees),
            fingers: Some(*fingers),
            duration_milliseconds: wire_duration(*duration),
        }),
        ElementInputAction::DoubleTap { application, query } => {
            Wire::ElementDoubleTapAction(trail_api::ElementDoubleTapAction {
                scope: element(),
                kind: kind(InputActionKind::DoubleTap),
                application: application.into(),
                query: query.into(),
            })
        }
        ElementInputAction::LongPress {
            application,
            query,
            duration,
        } => Wire::ElementLongPressAction(trail_api::ElementLongPressAction {
            scope: element(),
            kind: kind(InputActionKind::LongPress),
            application: application.into(),
            query: query.into(),
            duration_milliseconds: wire_duration(*duration),
        }),
        ElementInputAction::Type {
            application,
            query,
            text,
        } => Wire::ElementTypeAction(trail_api::ElementTypeAction {
            scope: element(),
            kind: kind(InputActionKind::Type),
            application: application.into(),
            query: query.into(),
            text: text.clone(),
        }),
        ElementInputAction::Fill {
            application,
            query,
            text,
        } => Wire::ElementFillAction(trail_api::ElementFillAction {
            scope: element(),
            kind: kind(InputActionKind::Fill),
            application: application.into(),
            query: query.into(),
            text: text.clone(),
        }),
    }
}

impl From<&InputAction> for trail_api::InputAction {
    fn from(source: &InputAction) -> Self {
        match source {
            InputAction::Physical(action) => wire_physical(action),
            InputAction::Element(action) => wire_element_action(action),
        }
    }
}

fn optional_unsigned(value: Option<i64>) -> Result<Option<u64>, TrailClientError> {
    value
        .map(|value| u64::try_from(value).map_err(|_| invalid_output("actionReceipt.duration")))
        .transpose()
}

fn normalized_point(
    source: trail_api::NormalizedPoint,
) -> Result<NormalizedPoint, TrailClientError> {
    NormalizedPoint::new(source.x, source.y)
}

fn application_target(
    source: trail_api::ApplicationTarget,
) -> Result<ApplicationTarget, TrailClientError> {
    match (source.kind, source.identifier) {
        (trail_api::ApplicationTargetKind::Foreground, None) => Ok(ApplicationTarget::Foreground),
        (trail_api::ApplicationTargetKind::Identifier, Some(identifier)) => {
            ApplicationTarget::identifier(identifier)
        }
        _ => Err(invalid_output("applicationTarget.identifier")),
    }
}

fn element_query(source: trail_api::ElementQuery) -> Result<ElementQuery, TrailClientError> {
    let role = source
        .role
        .map(|role| mapped(role.as_str(), PerceptionRole::from_raw, "elementQuery.role"))
        .transpose()?;
    ElementQuery::new(ElementQuerySource {
        value: source.value,
        label: source.label,
        accessibility_identifier: source.accessibility_identifier,
        role,
        index: source.index,
        element_id: source.element_id,
    })
}

fn element_match(source: Option<trail_api::ElementMatchKind>) -> Option<ElementMatchKind> {
    source.and_then(|matched| ElementMatchKind::from_raw(matched.as_str()))
}

impl TryFrom<trail_api::InputActionSummary> for InputActionSummary {
    type Error = TrailClientError;

    fn try_from(source: trail_api::InputActionSummary) -> Result<Self, Self::Error> {
        let field = "actionReceipt.action";
        let kind = mapped(source.kind.as_str(), InputActionKind::from_raw, field)?;
        let scope = mapped(source.scope.as_str(), InputScope::from_raw, field)?;
        let duration = optional_unsigned(source.duration_milliseconds)?;
        let hold_duration = optional_unsigned(source.hold_duration_milliseconds)?;
        let key = source
            .key
            .map(|key| mapped(key.as_str(), InputKey::from_raw, "actionReceipt.action.key"))
            .transpose()?;
        let button = source
            .button
            .map(|button| {
                mapped(
                    button.as_str(),
                    HardwareButton::from_raw,
                    "actionReceipt.action.button",
                )
            })
            .transpose()?;
        let mut summary = Self::new(kind, scope);
        summary.application = source.application.map(application_target).transpose()?;
        summary.query = source.query.map(element_query).transpose()?;
        summary.point = source.point.map(normalized_point).transpose()?;
        summary.end_point = source.end_point.map(normalized_point).transpose()?;
        summary.duration_milliseconds = duration;
        summary.hold_duration_milliseconds = hold_duration;
        summary.key = key;
        summary.button = button;
        summary.modifiers = source
            .modifiers
            .filter(|modifiers| !modifiers.is_empty())
            .map(|modifiers| {
                modifiers
                    .iter()
                    .filter_map(|modifier| InputKeyModifier::from_raw(modifier.as_str()))
                    .collect()
            });
        summary.text_utf8_byte_count = source.text_utf8_byte_count;
        summary.finger_count = source.finger_count;
        Ok(summary)
    }
}

impl TryFrom<trail_api::InputResolution> for InputResolution {
    type Error = TrailClientError;

    fn try_from(source: trail_api::InputResolution) -> Result<Self, Self::Error> {
        Ok(Self {
            method: mapped(
                source.method.as_str(),
                InputResolutionMethod::from_raw,
                "actionReceipt.resolution.method",
            )?,
            point: source.point.map(normalized_point).transpose()?,
            end_point: source.end_point.map(normalized_point).transpose()?,
            frame_in_screen_points: source
                .frame_in_screen_points
                .map(|frame| screen_rect(frame, false))
                .transpose()?,
            geometry: source.geometry.map(ScreenGeometry::try_from).transpose()?,
            matched_by: element_match(source.matched_by),
        })
    }
}

impl TryFrom<trail_api::ActionTiming> for ActionTiming {
    type Error = TrailClientError;

    fn try_from(source: trail_api::ActionTiming) -> Result<Self, Self::Error> {
        let invalid = |_| invalid_output("actionReceipt.timing");
        let queue = u64::try_from(source.queue_nanoseconds).map_err(invalid)?;
        let resolution = u64::try_from(source.resolution_nanoseconds).map_err(invalid)?;
        let dispatch = u64::try_from(source.dispatch_nanoseconds).map_err(invalid)?;
        let total = u64::try_from(source.total_nanoseconds).map_err(invalid)?;
        if queue > total || resolution > total || dispatch > total {
            return Err(invalid_output("actionReceipt.timing"));
        }
        Ok(Self {
            queue_nanoseconds: queue,
            resolution_nanoseconds: resolution,
            dispatch_nanoseconds: dispatch,
            total_nanoseconds: total,
        })
    }
}

impl TryFrom<trail_api::InputActionResponse> for ActionReceipt {
    type Error = TrailClientError;

    fn try_from(source: trail_api::InputActionResponse) -> Result<Self, Self::Error> {
        let receipt = source.receipt;
        let invalid = || invalid_output("actionReceipt");
        let generation = positive(receipt.generation).ok_or_else(invalid)?;
        let sequence = positive(receipt.sequence).ok_or_else(invalid)?;
        let kind = InputActionKind::from_raw(receipt.kind.as_str()).ok_or_else(invalid)?;
        let scope = InputScope::from_raw(receipt.scope.as_str()).ok_or_else(invalid)?;
        let outcome = InputOutcome::from_raw(receipt.outcome.as_str()).ok_or_else(invalid)?;
        let action = InputActionSummary::try_from(receipt.action)?;
        if action.kind != kind || action.scope != scope {
            return Err(invalid_output("actionReceipt.action"));
        }
        let resolution = receipt
            .resolution
            .map(InputResolution::try_from)
            .transpose()?;
        let timing = ActionTiming::try_from(receipt.timing)?;
        let target = match &action.application {
            Some(ApplicationTarget::Identifier(identifier))
                if kind == InputActionKind::Tap && scope == InputScope::Element =>
            {
                Some(identifier.as_str())
            }
            _ => None,
        };
        let synchronization = receipt
            .synchronization
            .map(|result| synchronization_result(result, target))
            .transpose()?;
        Ok(Self {
            action_id: receipt.action_id,
            device_id: receipt.device_id,
            session_id: receipt.session_id,
            generation,
            sequence,
            kind,
            scope,
            outcome,
            resolution,
            timing,
            synchronization,
            typed_field: receipt
                .typed_field
                .map(TypedFieldReading::try_from)
                .transpose()?,
            scroll: receipt.scroll.map(ScrollOutcome::try_from).transpose()?,
            screen_reader: receipt.screen_reader.map(ScreenReaderState::from),
            action,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<trail_api::ScrollOutcome> for ScrollOutcome {
    type Error = TrailClientError;

    fn try_from(source: trail_api::ScrollOutcome) -> Result<Self, Self::Error> {
        let direction = ScrollDirection::from_raw(source.direction.as_str());
        let container_holds = source
            .container_id
            .as_ref()
            .is_none_or(|id| id.starts_with("node-"));
        match direction {
            Some(direction) if source.swipes >= 0 && container_holds => Ok(Self {
                swipes: source.swipes,
                direction,
                container_id: source.container_id,
                reached_end: source.reached_end,
            }),
            _ => Err(invalid_output("scroll")),
        }
    }
}

impl TryFrom<trail_api::ScrollResponse> for ScrollResult {
    type Error = TrailClientError;

    fn try_from(source: trail_api::ScrollResponse) -> Result<Self, Self::Error> {
        if source.device_id.is_empty() || source.application_id.is_empty() {
            return Err(invalid_output("scroll"));
        }
        Ok(Self {
            device_id: source.device_id,
            application_id: source.application_id,
            scroll: source.scroll.try_into()?,
            element: source
                .element
                .map(ElementWaitOutcome::try_from)
                .transpose()?,
            terminal_snapshot: source
                .terminal_snapshot
                .map(PerceptionSnapshot::try_from)
                .transpose()?,
            screen_reader: source.screen_reader.map(ScreenReaderState::from),
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl ScrollRequest {
    /// The body that asks `device_id` for this scroll.
    pub fn wire(
        &self,
        device_id: &str,
        client_kind: TrailClientKind,
        client_instance_id: &str,
        perception_projection: Option<PerceptionProjection>,
    ) -> trail_api::ScrollRequest {
        trail_api::ScrollRequest {
            device_id: device_id.to_owned(),
            client_kind: wire_value(client_kind.as_str()).unwrap_or(trail_api::ClientKind::Unknown),
            client_instance_id: client_instance_id.to_owned(),
            application_id: self.application_id.clone(),
            until: self.until.as_ref().map(Into::into),
            direction: wire_value(self.direction.as_str()),
            within: self.within.as_ref().map(Into::into),
            max_swipes: Some(self.max_swipes),
            timeout_ms: Some(wire_integer(self.timeout_milliseconds)),
            perception_projection: perception_projection
                .and_then(|projection| wire_value(projection.as_str())),
            expect_screen_reader: self.expect_screen_reader.map(Into::into),
        }
    }
}

impl TryFrom<trail_api::ObservationReference> for ObservationReference {
    type Error = TrailClientError;

    fn try_from(source: trail_api::ObservationReference) -> Result<Self, Self::Error> {
        let invalid = || invalid_output("synchronization.baseline");
        let generation = positive(source.generation).ok_or_else(invalid)?;
        let mutation_sequence = u64::try_from(source.mutation_sequence).map_err(|_| invalid())?;
        if source.snapshot_id.is_empty()
            || source.device_id.is_empty()
            || source.application_id.is_empty()
            || source.session_id.is_empty()
            || !is_canonical_fingerprint(&source.semantic_fingerprint)
        {
            return Err(invalid());
        }
        Ok(Self {
            snapshot_id: source.snapshot_id,
            device_id: source.device_id,
            application_id: source.application_id,
            session_id: source.session_id,
            generation,
            mutation_sequence,
            semantic_fingerprint: source.semantic_fingerprint,
        })
    }
}

impl TryFrom<trail_api::VisualObservationReference> for VisualObservationReference {
    type Error = TrailClientError;

    fn try_from(source: trail_api::VisualObservationReference) -> Result<Self, Self::Error> {
        let invalid = || invalid_output("synchronization.visualObservation");
        let generation = positive(source.generation).ok_or_else(invalid)?;
        let mutation_sequence = u64::try_from(source.mutation_sequence).map_err(|_| invalid())?;
        let epoch = positive(source.epoch).ok_or_else(invalid)?;
        let sequence = positive(source.sequence).ok_or_else(invalid)?;
        if source.device_id.is_empty()
            || source.session_id.is_empty()
            || !is_canonical_fingerprint(&source.fingerprint)
        {
            return Err(invalid());
        }
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            mutation_sequence,
            epoch,
            sequence,
            fingerprint: source.fingerprint,
        })
    }
}

/// Reads a synchronization result. `after_tap_on` is the application an element tap named, which
/// lets the screen that follows a dismissed system dialog belong to that application.
pub fn synchronization_result(
    source: trail_api::SynchronizationResult,
    after_tap_on: Option<&str>,
) -> Result<SynchronizationResult, TrailClientError> {
    let first_change = optional_unsigned(source.timing.first_change_nanoseconds)?;
    let settle = optional_unsigned(source.timing.settle_nanoseconds)?;
    let invalid = || invalid_output("synchronization");
    let mode = SynchronizationMode::from_raw(source.mode.as_str())
        .filter(|mode| *mode != SynchronizationMode::Dispatch)
        .ok_or_else(invalid)?;
    let signal = SynchronizationSignal::from_raw(
        source
            .signal
            .unwrap_or(trail_api::SynchronizationSignal::Semantic)
            .as_str(),
    )
    .ok_or_else(invalid)?;
    let terminal =
        SynchronizationTerminal::from_raw(source.terminal.as_str()).ok_or_else(invalid)?;
    let total = u64::try_from(source.timing.total_nanoseconds).map_err(|_| invalid())?;
    if source.observation_count < 0 {
        return Err(invalid());
    }
    let baseline = source
        .baseline
        .map(ObservationReference::try_from)
        .transpose()?;
    let terminal_snapshot = source
        .terminal_snapshot
        .map(PerceptionSnapshot::try_from)
        .transpose()?;
    let visual_baseline = source
        .visual_baseline
        .map(VisualObservationReference::try_from)
        .transpose()?;
    let terminal_visual = source
        .terminal_visual_observation
        .map(VisualObservationReference::try_from)
        .transpose()?;
    let element = source
        .element
        .map(ElementWaitOutcome::try_from)
        .transpose()?;

    // An element wait reads the element itself (no baseline; its snapshot is best effort) and is
    // the only mode that ends `satisfied`.
    let is_element_wait = mode == SynchronizationMode::Element;
    // Dismissing a system dialog can return to the selected app. The action must still name the
    // dialog, and the new screen must follow the tap in the same generation.
    let returned_from_dialog = match (after_tap_on, &baseline, &terminal_snapshot) {
        (Some(target), Some(baseline), Some(snapshot)) => {
            !is_element_wait
                && source.changed
                && baseline.application_id == target
                && snapshot.mutation_sequence > baseline.mutation_sequence
        }
        _ => false,
    };
    let failed = terminal == SynchronizationTerminal::Failed;
    let element_holds = (is_element_wait || element.is_none())
        && (!is_element_wait || element.is_some() || source.observation_count == 0)
        && (is_element_wait || terminal != SynchronizationTerminal::Satisfied)
        && (!is_element_wait
            || (baseline.is_none()
                && visual_baseline.is_none()
                && matches!(
                    terminal,
                    SynchronizationTerminal::Satisfied
                        | SynchronizationTerminal::TimedOut
                        | SynchronizationTerminal::Failed
                )));
    // A `failed` settle (an acknowledged action whose generation retired) carries only the
    // evidence read before the failure, possibly none.
    let evidence_holds = (is_element_wait
        || failed
        || !signal.includes_semantic()
        || (baseline.is_some() && terminal_snapshot.is_some()))
        && (is_element_wait
            || failed
            || !signal.includes_visual()
            || (visual_baseline.is_some() && terminal_visual.is_some()));
    let semantic_pair_holds = match (&baseline, &terminal_snapshot) {
        (Some(baseline), Some(snapshot)) => {
            baseline.device_id == snapshot.device_id
                && (baseline.application_id == snapshot.application_id || returned_from_dialog)
                && baseline.session_id == snapshot.session_id
                && baseline.generation == snapshot.generation
        }
        _ => true,
    };
    let visual_pair_holds = match (&visual_baseline, &terminal_visual) {
        (Some(before), Some(after)) => {
            before.device_id == after.device_id
                && before.session_id == after.session_id
                && before.generation == after.generation
        }
        _ => true,
    };
    let baselines_agree = match (&baseline, &visual_baseline) {
        (Some(semantic), Some(visual)) => {
            semantic.device_id == visual.device_id
                && semantic.session_id == visual.session_id
                && semantic.generation == visual.generation
        }
        _ => true,
    };
    // `settled` may end with no change: a wait with no baseline settles on a screen that was
    // already still.
    let terminal_holds = (terminal != SynchronizationTerminal::Changed || source.changed)
        && (!failed || source.failure_code.is_some());
    if !(element_holds
        && evidence_holds
        && semantic_pair_holds
        && visual_pair_holds
        && baselines_agree
        && terminal_holds)
    {
        return Err(invalid_output("synchronization.provenance"));
    }
    // The wire carries both ends of the comparison even when the wait never completed a read.
    // Both are validated, but only a screen or frame observed in the wait is presented.
    let observed = source.observation_count > 0;
    Ok(SynchronizationResult {
        mode,
        signal,
        terminal,
        changed: source.changed,
        observation_count: source.observation_count,
        baseline,
        terminal_snapshot: terminal_snapshot.filter(|_| observed).map(Box::new),
        visual_baseline,
        terminal_visual_observation: terminal_visual.filter(|_| observed),
        timing: SynchronizationTiming {
            first_change_nanoseconds: first_change,
            settle_nanoseconds: settle,
            total_nanoseconds: total,
        },
        failure_code: source
            .failure_code
            .and_then(|code| TrailClientErrorCode::from_raw(code.as_str())),
        element,
    })
}

impl TryFrom<trail_api::SynchronizationResult> for SynchronizationResult {
    type Error = TrailClientError;

    fn try_from(source: trail_api::SynchronizationResult) -> Result<Self, Self::Error> {
        synchronization_result(source, None)
    }
}

impl TryFrom<trail_api::SynchronizationWaitResponse> for SynchronizationWaitResult {
    type Error = TrailClientError;

    fn try_from(source: trail_api::SynchronizationWaitResponse) -> Result<Self, Self::Error> {
        Ok(Self {
            synchronization: source.result.try_into()?,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<trail_api::ElementWaitOutcome> for ElementWaitOutcome {
    type Error = TrailClientError;

    fn try_from(source: trail_api::ElementWaitOutcome) -> Result<Self, Self::Error> {
        let invalid = || invalid_output("synchronization.element");
        let until = ElementWaitUntil::from_raw(source.until.as_str()).ok_or_else(invalid)?;
        let state = ElementWaitState::from_raw(source.state.as_str()).ok_or_else(invalid)?;
        if source.candidate_count < 0 {
            return Err(invalid());
        }
        let element = source
            .element
            .map(|element| {
                Ok::<_, TrailClientError>(ElementWaitElement {
                    accessibility_identifier: element.accessibility_identifier,
                    label: element.label,
                    title: element.title,
                    value: element.value,
                    role: element
                        .role
                        .map(|role| {
                            mapped(
                                role.as_str(),
                                PerceptionRole::from_raw,
                                "synchronization.element.role",
                            )
                        })
                        .transpose()?,
                    frame_in_screen_points: element
                        .frame_in_screen_points
                        .map(|frame| screen_rect(frame, false))
                        .transpose()?,
                    enabled: element.enabled,
                    on_screen: element.on_screen,
                })
            })
            .transpose()?;
        Ok(Self {
            until,
            satisfied: source.satisfied,
            state,
            matched_by: element_match(source.matched_by),
            text_matched_by: element_match(source.text_matched_by),
            candidate_count: source.candidate_count,
            element,
            covered_by: source.covered_by,
            system_owner: source.system_owner,
        })
    }
}
