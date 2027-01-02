//! Input actions, their requests and receipts.

use std::collections::HashSet;
use std::sync::Arc;

use trail_base::{DeviceId, TrailError, TrailErrorCode};

pub use trail_api::{
    ActionReceiptOutcome as InputOutcome, HardwareButton, HardwareButtonPhase, InputActionKind, InputKey,
    InputKeyModifier, InputResolutionMethod, InputScope, ScreenStreamPointerPhase as InteractivePointerPhase,
};

use super::*;
use crate::perception::{PerceptionRole, PerceptionSnapshot};
use crate::screen::{ScreenGeometry, ScreenRect};
use crate::session::ScrollOutcome;
use crate::stream::{ScreenTouchKind, gesture_path};
use crate::synchronization::{InputCompletionPolicy, SynchronizationMode, SynchronizationResult, includes_semantic};
use crate::text::is_control_scalar;

pub mod input_limits {
    pub const MAXIMUM_TEXT_BYTES: usize = 16 * 1_024;
    pub const MAXIMUM_SELECTOR_BYTES: usize = 16 * 1_024;
    pub const MAXIMUM_APPLICATION_ID_BYTES: usize = 255;
    pub const MAXIMUM_DURATION_MILLISECONDS: u64 = 10_000;
}

fn invalid(message: impl Into<String>) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, message)
}

#[derive(Debug, Clone, Copy, PartialEq)]
#[non_exhaustive]
pub struct NormalizedPoint {
    pub x: f64,
    pub y: f64,
}

impl NormalizedPoint {
    pub fn new(x: f64, y: f64) -> Result<Self, TrailError> {
        if !((0.0..=1.0).contains(&x) && (0.0..=1.0).contains(&y)) {
            return Err(invalid("Normalized input coordinates must be finite values in 0...1."));
        }
        Ok(Self { x, y })
    }
}

/// One finger of an interactive pointer frame. `id` stays the same while the finger is down; it may
/// be reused by a later finger once this one has ended or been cancelled.
#[derive(Debug, Clone, Copy, PartialEq)]
#[non_exhaustive]
pub struct InteractivePointerContact {
    pub id: u8,
    pub phase: InteractivePointerPhase,
    pub point: NormalizedPoint,
}

impl InteractivePointerContact {
    /// Highest finger identifier (Android's slot limit is 10; the touch reports take 0...9).
    pub const MAXIMUM_IDENTIFIER: u8 = 9;

    pub fn new(id: u8, phase: InteractivePointerPhase, point: NormalizedPoint) -> Result<Self, TrailError> {
        if id > Self::MAXIMUM_IDENTIFIER {
            return Err(invalid(format!(
                "An interactive pointer contact ID must be 0 through {}.",
                Self::MAXIMUM_IDENTIFIER
            )));
        }
        Ok(Self { id, phase, point })
    }
}

/// One frame of a live pointer gesture: every finger down in it, each with its own phase, so
/// fingers come down and lift one by one. The gesture lives from its first frame (every contact
/// `Began`) until a frame whose contacts are all `Ended` or `Cancelled`. A contact that ended or
/// was cancelled leaves the next frame; one that is still down appears in every frame (`Moved` when
/// it did not begin or lift). Ordering rules that depend on the previous frame (a `Began` once per
/// id, `Moved` only for a finger down) are checked by the stream's pointer controller, not here.
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct InteractivePointerEvent {
    pub gesture_id: String,
    pub sequence: u64,
    /// Every finger of the frame, in a stable order (by first `Began`).
    pub contacts: Vec<InteractivePointerContact>,
}

impl InteractivePointerEvent {
    /// Most fingers down at once in one interactive frame.
    pub const MAXIMUM_FINGER_COUNT: usize = 5;

    fn finger_count_error() -> TrailError {
        invalid(format!("An interactive pointer frame carries 1 through {} fingers.", Self::MAXIMUM_FINGER_COUNT))
    }

    pub fn new(
        gesture_id: impl Into<String>,
        sequence: u64,
        contacts: Vec<InteractivePointerContact>,
    ) -> Result<Self, TrailError> {
        let gesture_id = gesture_id.into();
        if gesture_id.is_empty() || gesture_id.len() > 256 {
            return Err(invalid("The interactive pointer gesture ID must contain 1 through 256 UTF-8 bytes."));
        }
        if sequence == 0 {
            return Err(invalid("The interactive pointer sequence must be positive."));
        }
        if !(1..=Self::MAXIMUM_FINGER_COUNT).contains(&contacts.len()) {
            return Err(Self::finger_count_error());
        }
        let ids: HashSet<u8> = contacts.iter().map(|c| c.id).collect();
        if ids.len() != contacts.len() {
            return Err(invalid("An interactive pointer frame repeats a contact ID."));
        }
        Ok(Self { gesture_id, sequence, contacts })
    }

    /// Fingers that come down and lift together (ids 0...N-1, all in `phase`): the fixed-count
    /// gesture the Desktop and the automation planner send.
    pub fn together(
        gesture_id: impl Into<String>,
        sequence: u64,
        phase: InteractivePointerPhase,
        points: &[NormalizedPoint],
    ) -> Result<Self, TrailError> {
        if points.len() > usize::from(InteractivePointerContact::MAXIMUM_IDENTIFIER) + 1 {
            return Err(Self::finger_count_error());
        }
        let contacts = points
            .iter()
            .enumerate()
            .map(|(i, &point)| InteractivePointerContact::new(i as u8, phase, point))
            .collect::<Result<_, _>>()?;
        Self::new(gesture_id, sequence, contacts)
    }

    /// Every finger's point, in `contacts` order.
    pub fn points(&self) -> Vec<NormalizedPoint> {
        self.contacts.iter().map(|c| c.point).collect()
    }

    /// The first finger: the whole gesture for a single finger.
    pub fn point(&self) -> NormalizedPoint {
        self.contacts[0].point
    }

    pub fn finger_count(&self) -> usize {
        self.contacts.len()
    }

    /// The frame's phase as a whole: `Began` when every contact began, `Ended`/`Cancelled` when
    /// every contact lifted (cancelled when any of them was cancelled), else `Moved`. For a single
    /// finger it is that finger's phase.
    pub fn phase(&self) -> InteractivePointerPhase {
        use InteractivePointerPhase::*;
        if self.contacts.iter().all(|c| c.phase == Began) {
            Began
        } else if self.is_final() {
            if self.contacts.iter().any(|c| c.phase == Cancelled) { Cancelled } else { Ended }
        } else {
            Moved
        }
    }

    /// The frame lifts every finger: the gesture's last frame.
    pub fn is_final(&self) -> bool {
        use InteractivePointerPhase::*;
        self.contacts.iter().all(|c| matches!(c.phase, Ended | Cancelled))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct InputDuration {
    pub milliseconds: u64,
}

impl InputDuration {
    pub fn new(milliseconds: u64) -> Result<Self, TrailError> {
        if milliseconds > input_limits::MAXIMUM_DURATION_MILLISECONDS {
            return Err(invalid("Input duration exceeds the 10 second limit."));
        }
        Ok(Self { milliseconds })
    }
}

/// The selectors of an [`ElementTarget`], before validation.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash)]
pub struct ElementTargetSelectors {
    pub stable_id: Option<String>,
    pub accessibility_identifier: Option<String>,
    pub label: Option<String>,
    pub title: Option<String>,
    pub text: Option<String>,
    pub role: Option<PerceptionRole>,
    pub ordinal: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct ElementTarget {
    pub stable_id: Option<String>,
    pub accessibility_identifier: Option<String>,
    pub label: Option<String>,
    pub title: Option<String>,
    pub text: Option<String>,
    pub role: Option<PerceptionRole>,
    pub ordinal: Option<i64>,
}

impl ElementTarget {
    pub fn new(selectors: ElementTargetSelectors) -> Result<Self, TrailError> {
        let ElementTargetSelectors { stable_id, accessibility_identifier, label, title, text, role, ordinal } =
            selectors;
        let fields = [
            ("accessibilityIdentifier", &accessibility_identifier),
            ("label", &label),
            ("title", &title),
            ("text", &text),
        ];
        if stable_id.is_none() && role.is_none() && fields.iter().all(|(_, v)| v.is_none()) {
            return Err(invalid("An element target requires at least one semantic selector."));
        }
        if let Some(stable_id) = &stable_id {
            let canonical = stable_id
                .strip_prefix("stable-")
                .is_some_and(|hex| hex.len() == 64 && hex.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')));
            if !canonical {
                return Err(invalid("Element stable ID must be a canonical SHA-256 identity."));
            }
        }
        for (name, value) in fields {
            let Some(value) = value else { continue };
            if value.is_empty()
                || value.len() > input_limits::MAXIMUM_SELECTOR_BYTES
                || value.chars().any(is_control_scalar)
            {
                return Err(invalid("Element selector is empty, oversized, or contains control characters.")
                    .detail("field", name));
            }
        }
        if ordinal.is_some_and(|o| o < 0) {
            return Err(invalid("Element target ordinal must be zero or greater."));
        }
        Ok(Self { stable_id, accessibility_identifier, label, title, text, role, ordinal })
    }
}

/// The wire and the CLI order of the modifiers.
const MODIFIER_ORDER: [InputKeyModifier; 4] =
    [InputKeyModifier::Shift, InputKeyModifier::Control, InputKeyModifier::Option, InputKeyModifier::Command];

/// A modifier held around a key (`press_key`). The names are Trail's own; each platform maps them
/// to its left-hand modifier key.
pub trait InputKeyModifierExt: Sized {
    /// HID keyboard usage (page 0x07) of the left-hand modifier key.
    fn hid_usage(self) -> u16;
    /// `modifiers` in the stable order (shift, control, option, command).
    fn ordered(modifiers: &HashSet<Self>) -> Vec<Self>;
}

impl InputKeyModifierExt for InputKeyModifier {
    fn hid_usage(self) -> u16 {
        match self {
            Self::Control => 0xE0,
            Self::Shift => 0xE1,
            Self::Option => 0xE2,
            Self::Command => 0xE3,
        }
    }

    fn ordered(modifiers: &HashSet<Self>) -> Vec<Self> {
        MODIFIER_ORDER.into_iter().filter(|m| modifiers.contains(m)).collect()
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum PhysicalInputAction {
    Tap {
        point: NormalizedPoint,
    },
    DoubleTap {
        point: NormalizedPoint,
    },
    LongPress {
        point: NormalizedPoint,
        duration: InputDuration,
    },
    Swipe {
        from: NormalizedPoint,
        to: NormalizedPoint,
        duration: InputDuration,
    },
    Drag {
        from: NormalizedPoint,
        to: NormalizedPoint,
        hold_duration: InputDuration,
        move_duration: InputDuration,
    },
    TypeFocused {
        text: String,
    },
    /// A key with the modifiers held around it.
    PressKey {
        key: InputKey,
        modifiers: HashSet<InputKeyModifier>,
    },
    Home,
    Back {
        best_effort: bool,
    },
    AppSwitcher,
    Shake,
    /// A finite press: down, `hold`, then up. Live holds driven by a person use the screen stream's
    /// `button` command instead.
    PressButton {
        button: HardwareButton,
        hold: InputDuration,
    },
    /// Two to five fingers at once (one through five for `MultiTouchGesture::Paths`): pinch,
    /// rotation, a multi-finger tap or swipe. Platforms play its `MultiTouchPlan`.
    MultiTouch(MultiTouchGesture),
}

#[derive(Debug, Clone, PartialEq)]
pub enum ElementInputAction {
    Tap {
        application: ApplicationTarget,
        query: ElementQuery,
    },
    DoubleTap {
        application: ApplicationTarget,
        query: ElementQuery,
    },
    LongPress {
        application: ApplicationTarget,
        query: ElementQuery,
        duration: InputDuration,
    },
    Type {
        application: ApplicationTarget,
        query: ElementQuery,
        text: String,
    },
    /// Replaces the field's whole value with `text`; an empty `text` clears it. Unlike `Type`,
    /// which appends at the caret, the field ends with `text` as the app formats it. The receipt
    /// echoes what the field holds afterwards (`ActionReceipt::typed_field`) without judging it.
    Fill {
        application: ApplicationTarget,
        query: ElementQuery,
        text: String,
    },
    /// Several fingers around the element's center (a two-finger tap, a pinch). The Runtime
    /// resolves the query exactly as for `Tap`, then plays the gesture as a physical
    /// `MultiTouchGesture` at the element's center.
    MultiTouch {
        application: ApplicationTarget,
        query: ElementQuery,
        gesture: ElementMultiTouch,
    },
}

impl ElementInputAction {
    pub fn application(&self) -> &ApplicationTarget {
        match self {
            Self::Tap { application, .. }
            | Self::DoubleTap { application, .. }
            | Self::LongPress { application, .. }
            | Self::Type { application, .. }
            | Self::Fill { application, .. }
            | Self::MultiTouch { application, .. } => application,
        }
    }

    pub fn query(&self) -> &ElementQuery {
        match self {
            Self::Tap { query, .. }
            | Self::DoubleTap { query, .. }
            | Self::LongPress { query, .. }
            | Self::Type { query, .. }
            | Self::Fill { query, .. }
            | Self::MultiTouch { query, .. } => query,
        }
    }

    pub fn is_multi_touch(&self) -> bool {
        matches!(self, Self::MultiTouch { .. })
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum InputAction {
    Physical(PhysicalInputAction),
    Element(Box<ElementInputAction>),
}

impl InputAction {
    /// An element action that writes into a text field (`type`, `fill`, a clear), whose receipt
    /// echoes the field when the completion read the screen afterwards.
    pub fn enters_text(&self) -> bool {
        matches!(self, Self::Element(action) if matches!(
            **action,
            ElementInputAction::Type { .. } | ElementInputAction::Fill { .. }
        ))
    }
}

/// Adapter-facing action after the Runtime has selected an app and grounded one fresh snapshot.
#[derive(Debug, Clone, PartialEq)]
pub enum PlatformElementInputAction {
    Tap {
        application_id: String,
        target: ElementTarget,
    },
    DoubleTap {
        application_id: String,
        target: ElementTarget,
    },
    LongPress {
        application_id: String,
        target: ElementTarget,
        duration: InputDuration,
    },
    Type {
        application_id: String,
        target: ElementTarget,
        text: String,
    },
    /// Replace the identified editor's whole value. The receipt echoes the field afterwards.
    Fill {
        application_id: String,
        target: ElementTarget,
        text: String,
    },
}

impl PlatformElementInputAction {
    pub fn target(&self) -> &ElementTarget {
        match self {
            Self::Tap { target, .. }
            | Self::DoubleTap { target, .. }
            | Self::LongPress { target, .. }
            | Self::Type { target, .. }
            | Self::Fill { target, .. } => target,
        }
    }

    pub fn application_id(&self) -> &str {
        match self {
            Self::Tap { application_id, .. }
            | Self::DoubleTap { application_id, .. }
            | Self::LongPress { application_id, .. }
            | Self::Type { application_id, .. }
            | Self::Fill { application_id, .. } => application_id,
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum PlatformInputAction {
    Physical(PhysicalInputAction),
    Element(PlatformElementInputAction),
}

#[derive(Debug, Clone, PartialEq)]
pub struct PlatformInputActionRequest {
    pub action_id: String,
    pub action: PlatformInputAction,
    /// The element the Runtime resolved, for a platform that grounds in the Runtime
    /// (`ElementGrounding::Runtime`). Absent for physical input and for a platform that resolves
    /// the target itself.
    pub grounding: Option<Box<GroundedElement>>,
    /// See `InputActionRequest::scrolls_past_screen_reader`.
    pub scrolls_past_screen_reader: bool,
    /// See `InputActionRequest::deadline`.
    pub deadline: Option<u64>,
}

#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct InputActionRequest {
    pub action_id: String,
    pub action: InputAction,
    pub completion: InputCompletionPolicy,
    /// Scroll until the element is actionable before acting. Explicit only, never implied; element
    /// actions only.
    pub scroll_into_view: bool,
    /// The reader state this action needs; checked before anything runs.
    pub expect_screen_reader: Option<ScreenReaderExpectation>,
    /// A swipe the app must get as a scroll even with a screen reader on, which reads a
    /// one-finger swipe as its own gesture: the platform scrolls the way a person does with the
    /// reader on (TalkBack: two fingers). Set by the scroll operation only, so a
    /// platform also tells a scroll's swipe from a person's by it; physical swipe only.
    pub scrolls_past_screen_reader: bool,
    /// The reading the caller decided this action on (a plan step's wait for its target). The
    /// action grounds on it instead of reading the screen again, but only when nothing changed the
    /// device since it was read; otherwise it reads as usual.
    pub decided_on: Option<Arc<PerceptionSnapshot>>,
    /// Another attempt at an action whose first attempt sent nothing (see [`UndispatchedInput`]):
    /// a video already keeps the action, from the first attempt, and keeps it once.
    pub retried: bool,
    /// When the step this action belongs to ends, on the monotonic clock. A platform that holds the
    /// touch for something to leave the screen touches before it.
    pub deadline: Option<u64>,
}

fn is_canonical_uuid(id: &str) -> bool {
    id.len() == 36
        && id.bytes().enumerate().all(|(i, b)| match i {
            8 | 13 | 18 | 23 => b == b'-',
            _ => matches!(b, b'0'..=b'9' | b'a'..=b'f'),
        })
}

impl InputActionRequest {
    pub fn new(
        action_id: impl Into<String>,
        action: InputAction,
        completion: InputCompletionPolicy,
        scroll_into_view: bool,
        expect_screen_reader: Option<ScreenReaderExpectation>,
        scrolls_past_screen_reader: bool,
    ) -> Result<Self, TrailError> {
        let action_id = action_id.into();
        if !is_canonical_uuid(&action_id) {
            return Err(invalid("Input action ID must be a canonical lowercase UUID."));
        }
        validate_action(&action)?;
        validate_completion(&completion, &action)?;
        if scrolls_past_screen_reader && !matches!(action, InputAction::Physical(PhysicalInputAction::Swipe { .. })) {
            return Err(invalid("`scrollsPastScreenReader` only applies to a physical swipe."));
        }
        if scroll_into_view && matches!(action, InputAction::Physical(_)) {
            return Err(invalid("`scrollIntoView` only applies to an element action."));
        }
        Ok(Self {
            action_id,
            action,
            completion,
            scroll_into_view,
            expect_screen_reader,
            scrolls_past_screen_reader,
            decided_on: None,
            retried: false,
            deadline: None,
        })
    }

    /// The same request, decided on `screen` (see [`Self::decided_on`]).
    #[must_use]
    pub fn deciding_on(mut self, screen: Option<Arc<PerceptionSnapshot>>) -> Self {
        self.decided_on = screen;
        self
    }

    /// The same request, as another attempt (see [`Self::retried`]).
    #[must_use]
    pub fn retrying(mut self, retried: bool) -> Self {
        self.retried = retried;
        self
    }

    /// The same request, in a step that ends at `deadline` (see [`Self::deadline`]).
    #[must_use]
    pub fn until(mut self, deadline: u64) -> Self {
        self.deadline = Some(deadline);
        self
    }
}

/// An Element Input failure found on the screen the action grounded on, before anything was sent
/// to the device: the target was missing, changed or not one text field there. A caller with time
/// left may read the screen again and try once more; the device has nothing of this action.
pub struct UndispatchedInput;

impl UndispatchedInput {
    const DETAIL: (&str, &str) = ("dispatched", "false");

    #[must_use]
    pub fn mark(error: TrailError) -> TrailError {
        error.detail(Self::DETAIL.0, Self::DETAIL.1)
    }

    pub fn marks(error: &TrailError) -> bool {
        error.details.iter().any(|detail| detail.key == Self::DETAIL.0 && detail.value == Self::DETAIL.1)
    }
}

fn validate_completion(completion: &InputCompletionPolicy, action: &InputAction) -> Result<(), TrailError> {
    if completion.mode == SynchronizationMode::Element {
        return Err(invalid("Element mode is for explicit waits; an input completes by dispatch, change or settled."));
    }
    if completion.mode == SynchronizationMode::Dispatch {
        return Ok(());
    }
    match action {
        InputAction::Element(action) => {
            if let ApplicationTarget::Identifier(application_id) = action.application()
                && completion.application_id.as_ref().is_some_and(|requested| requested != application_id)
            {
                return Err(invalid("Input and synchronization application identifiers must agree."));
            }
        }
        InputAction::Physical(_) => {
            if includes_semantic(completion.signal) && completion.application_id.is_none() {
                return Err(invalid("Semantically synchronized physical input requires an application identifier."));
            }
        }
    }
    Ok(())
}

fn validate_action(action: &InputAction) -> Result<(), TrailError> {
    use ElementInputAction as Element;
    use PhysicalInputAction as Physical;
    match action {
        InputAction::Physical(action) => match action {
            Physical::Tap { .. }
            | Physical::DoubleTap { .. }
            | Physical::PressKey { .. }
            | Physical::Home
            | Physical::Back { .. }
            | Physical::AppSwitcher
            | Physical::Shake
            | Physical::PressButton { .. } => Ok(()),
            Physical::LongPress { duration, .. } => require_at_least(*duration, 250, "duration"),
            Physical::Swipe { from, to, duration } => {
                require_distinct(from, to)?;
                require_at_least(*duration, 50, "duration")
            }
            Physical::Drag { from, to, move_duration, .. } => {
                require_distinct(from, to)?;
                require_at_least(*move_duration, 50, "moveDuration")
            }
            Physical::TypeFocused { text } => validate_text(text),
            Physical::MultiTouch(gesture) => gesture.validate(),
        },
        InputAction::Element(action) => {
            if let ApplicationTarget::Identifier(value) = action.application() {
                ApplicationTarget::identifier(value.clone())?;
            }
            match &**action {
                Element::Tap { .. } | Element::DoubleTap { .. } => Ok(()),
                Element::LongPress { duration, .. } => require_at_least(*duration, 250, "duration"),
                Element::Type { text, .. } => validate_text(text),
                Element::Fill { text, .. } => validate_fill_text(text),
                Element::MultiTouch { gesture, .. } => gesture.validate(),
            }
        }
    }
}

fn validate_text(text: &str) -> Result<(), TrailError> {
    if text.is_empty() || text.len() > input_limits::MAXIMUM_TEXT_BYTES {
        return Err(invalid("Input text must contain 1...16384 UTF-8 bytes."));
    }
    Ok(())
}

/// A fill's text may be empty: that is the clear.
fn validate_fill_text(text: &str) -> Result<(), TrailError> {
    if text.len() > input_limits::MAXIMUM_TEXT_BYTES {
        return Err(invalid("Fill text must contain 0...16384 UTF-8 bytes."));
    }
    Ok(())
}

fn require_at_least(duration: InputDuration, minimum: u64, field: &str) -> Result<(), TrailError> {
    if duration.milliseconds < minimum {
        return Err(invalid("Input duration is below the supported minimum.").detail("field", field));
    }
    Ok(())
}

fn require_distinct(from: &NormalizedPoint, to: &NormalizedPoint) -> Result<(), TrailError> {
    if from == to {
        return Err(invalid("Swipe and drag require distinct start and end points."));
    }
    Ok(())
}

#[derive(Debug, Clone, PartialEq)]
pub struct InputActionSummary {
    pub kind: InputActionKind,
    pub scope: InputScope,
    pub application: Option<ApplicationTarget>,
    pub query: Option<ElementQuery>,
    pub point: Option<NormalizedPoint>,
    pub end_point: Option<NormalizedPoint>,
    pub duration_milliseconds: Option<u64>,
    pub hold_duration_milliseconds: Option<u64>,
    pub key: Option<InputKey>,
    pub button: Option<HardwareButton>,
    /// Modifiers held around `key`, in the stable order; `None` for a bare key.
    pub modifiers: Option<Vec<InputKeyModifier>>,
    pub text_utf8_byte_count: Option<usize>,
    /// Fingers on the screen together; `None` for a single-finger or fingerless action.
    pub finger_count: Option<usize>,
}

impl InputActionSummary {
    fn new(kind: InputActionKind, scope: InputScope) -> Self {
        Self {
            kind,
            scope,
            application: None,
            query: None,
            point: None,
            end_point: None,
            duration_milliseconds: None,
            hold_duration_milliseconds: None,
            key: None,
            button: None,
            modifiers: None,
            text_utf8_byte_count: None,
            finger_count: None,
        }
    }
}

impl MultiTouchGesture {
    pub fn summary(&self) -> InputActionSummary {
        let physical = |kind| InputActionSummary::new(kind, InputScope::Physical);
        let fingers = Some(self.finger_count());
        let duration = self.duration().map(|d| d.milliseconds);
        let (kind, point, end_point) = match self {
            Self::Tap { point, .. } => (InputActionKind::Tap, Some(*point), None),
            Self::Swipe { from, to, .. } => (InputActionKind::Swipe, Some(*from), Some(*to)),
            Self::Pinch { center, .. } => (InputActionKind::Pinch, Some(*center), None),
            Self::Paths { from, .. } => (InputActionKind::MultiTouch, from.first().copied(), None),
        };
        InputActionSummary {
            point,
            end_point,
            duration_milliseconds: duration,
            finger_count: fingers,
            ..physical(kind)
        }
    }
}

impl InputAction {
    pub fn summary(&self) -> InputActionSummary {
        match self {
            Self::Physical(action) => physical_summary(action),
            Self::Element(action) => element_summary(action),
        }
    }
}

fn physical_summary(action: &PhysicalInputAction) -> InputActionSummary {
    use InputActionKind as Kind;
    use PhysicalInputAction as Action;
    let summary = |kind| InputActionSummary::new(kind, InputScope::Physical);
    match action {
        Action::Tap { point } => InputActionSummary { point: Some(*point), ..summary(Kind::Tap) },
        Action::DoubleTap { point } => InputActionSummary { point: Some(*point), ..summary(Kind::DoubleTap) },
        Action::LongPress { point, duration } => InputActionSummary {
            point: Some(*point),
            duration_milliseconds: Some(duration.milliseconds),
            ..summary(Kind::LongPress)
        },
        Action::Swipe { from, to, duration } => InputActionSummary {
            point: Some(*from),
            end_point: Some(*to),
            duration_milliseconds: Some(duration.milliseconds),
            ..summary(Kind::Swipe)
        },
        Action::Drag { from, to, hold_duration, move_duration } => InputActionSummary {
            point: Some(*from),
            end_point: Some(*to),
            duration_milliseconds: Some(move_duration.milliseconds),
            hold_duration_milliseconds: Some(hold_duration.milliseconds),
            ..summary(Kind::Drag)
        },
        Action::TypeFocused { text } => {
            InputActionSummary { text_utf8_byte_count: Some(text.len()), ..summary(Kind::Type) }
        }
        Action::PressKey { key, modifiers } => InputActionSummary {
            key: Some(*key),
            modifiers: (!modifiers.is_empty()).then(|| InputKeyModifier::ordered(modifiers)),
            ..summary(Kind::PressKey)
        },
        Action::Home => summary(Kind::Home),
        Action::Back { .. } => summary(Kind::Back),
        Action::AppSwitcher => summary(Kind::AppSwitcher),
        Action::Shake => summary(Kind::Shake),
        Action::PressButton { button, hold } => InputActionSummary {
            hold_duration_milliseconds: Some(hold.milliseconds),
            button: Some(*button),
            ..summary(Kind::PressButton)
        },
        Action::MultiTouch(gesture) => gesture.summary(),
    }
}

fn element_summary(action: &ElementInputAction) -> InputActionSummary {
    use ElementInputAction as Action;
    use InputActionKind as Kind;
    let summary = |kind| InputActionSummary {
        application: Some(action.application().clone()),
        query: Some(action.query().clone()),
        ..InputActionSummary::new(kind, InputScope::Element)
    };
    match action {
        Action::Tap { .. } => summary(Kind::Tap),
        Action::DoubleTap { .. } => summary(Kind::DoubleTap),
        Action::LongPress { duration, .. } => {
            InputActionSummary { duration_milliseconds: Some(duration.milliseconds), ..summary(Kind::LongPress) }
        }
        Action::Type { text, .. } => {
            InputActionSummary { text_utf8_byte_count: Some(text.len()), ..summary(Kind::Type) }
        }
        // Zero bytes is the clear, said explicitly rather than by omission.
        Action::Fill { text, .. } => {
            InputActionSummary { text_utf8_byte_count: Some(text.len()), ..summary(Kind::Fill) }
        }
        Action::MultiTouch { gesture, .. } => match gesture {
            ElementMultiTouch::Tap { fingers } => {
                InputActionSummary { finger_count: Some(*fingers), ..summary(Kind::Tap) }
            }
            ElementMultiTouch::Pinch { fingers, duration, .. } => InputActionSummary {
                duration_milliseconds: Some(duration.milliseconds),
                finger_count: Some(*fingers),
                ..summary(Kind::Pinch)
            },
        },
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct InputResolution {
    pub method: InputResolutionMethod,
    pub target: Option<ElementTarget>,
    pub point: Option<NormalizedPoint>,
    pub end_point: Option<NormalizedPoint>,
    pub frame_in_screen_points: Option<ScreenRect>,
    pub geometry: Option<ScreenGeometry>,
    /// How the element query found the element: its exact text, or the tolerant fallback. Absent
    /// for physical input.
    pub matched_by: Option<ElementMatchKind>,
}

impl InputResolution {
    pub fn new(method: InputResolutionMethod) -> Self {
        Self {
            method,
            target: None,
            point: None,
            end_point: None,
            frame_in_screen_points: None,
            geometry: None,
            matched_by: None,
        }
    }

    /// The same resolution, saying how its element was found.
    #[must_use]
    pub fn matched(mut self, kind: ElementMatchKind) -> Self {
        self.matched_by = Some(kind);
        self
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct PerformedTouchPoint {
    pub x: f64,
    pub y: f64,
    /// Milliseconds from the finger going down.
    pub ms: u64,
}

impl PerformedTouchPoint {
    pub fn at(point: NormalizedPoint, ms: u64) -> Self {
        Self { x: point.x, y: point.y, ms }
    }
}

/// One finger the platform put on the screen while it carried out an action: the element's own tap,
/// the tap that gives a field focus before typing, the caret tap of a fill, the edge swipe of Back.
/// Whatever touches the screen is told, so the mirrors draw it and the video keeps it.
#[derive(Debug, Clone, PartialEq)]
pub struct PerformedTouch {
    pub kind: ScreenTouchKind,
    /// Upright and normalized, as every Trail coordinate.
    pub points: Vec<PerformedTouchPoint>,
    /// The finger lifts at `max(duration_milliseconds, last point)`.
    pub duration_milliseconds: u64,
    /// When the finger went down, in milliseconds after the platform began the action.
    pub start_milliseconds: u64,
}

impl PerformedTouch {
    fn of(
        kind: ScreenTouchKind,
        points: Vec<PerformedTouchPoint>,
        duration_milliseconds: u64,
        start_milliseconds: u64,
    ) -> Self {
        Self { kind, points, duration_milliseconds, start_milliseconds }
    }

    pub fn tap(point: NormalizedPoint, start_milliseconds: u64) -> Self {
        let points = vec![PerformedTouchPoint::at(point, 0)];
        Self::of(ScreenTouchKind::Tap, points, 0, start_milliseconds)
    }

    pub fn double_tap(point: NormalizedPoint, start_milliseconds: u64) -> Self {
        let points = vec![PerformedTouchPoint::at(point, 0)];
        Self::of(ScreenTouchKind::DoubleTap, points, 0, start_milliseconds)
    }

    pub fn long_press(point: NormalizedPoint, milliseconds: u64, start_milliseconds: u64) -> Self {
        let points = vec![PerformedTouchPoint::at(point, 0), PerformedTouchPoint::at(point, milliseconds)];
        Self::of(ScreenTouchKind::LongPress, points, milliseconds, start_milliseconds)
    }

    pub fn swipe(from: NormalizedPoint, to: NormalizedPoint, milliseconds: u64, start_milliseconds: u64) -> Self {
        let points = vec![PerformedTouchPoint::at(from, 0), PerformedTouchPoint::at(to, milliseconds)];
        Self::of(ScreenTouchKind::Swipe, points, milliseconds, start_milliseconds)
    }

    /// The touch a physical action makes, or `None` for one that puts no finger on the screen.
    pub fn from_action(action: &PhysicalInputAction, start_milliseconds: u64) -> Option<Self> {
        let path = gesture_path(action)?;
        Some(Self::of(
            path.kind,
            path.points.iter().map(|p| PerformedTouchPoint { x: p.x, y: p.y, ms: p.ms }).collect(),
            path.duration_milliseconds,
            start_milliseconds,
        ))
    }

    /// The same touch, started `milliseconds` later (a step inside a longer action).
    #[must_use]
    pub fn delayed(mut self, milliseconds: u64) -> Self {
        self.start_milliseconds = self.start_milliseconds.wrapping_add(milliseconds);
        self
    }
}

/// Collects the touches of the steps of one platform action, each step's touches shifted by when
/// that step began after the action did.
#[derive(Debug, Clone)]
pub struct PerformedTouchLog {
    started_at_nanoseconds: u64,
    pub touches: Vec<PerformedTouch>,
}

impl PerformedTouchLog {
    /// `now` is a monotonic nanosecond reading, the same clock each `add` passes.
    pub fn new(now: u64) -> Self {
        Self { started_at_nanoseconds: now, touches: Vec::new() }
    }

    pub fn add(&mut self, step_touches: Vec<PerformedTouch>, step_started_at_nanoseconds: u64) {
        let offset = step_started_at_nanoseconds.saturating_sub(self.started_at_nanoseconds) / 1_000_000;
        self.touches.extend(step_touches.into_iter().map(|t| t.delayed(offset)));
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct PlatformActionResult {
    pub resolution: Option<InputResolution>,
    pub resolution_nanoseconds: u64,
    pub dispatch_nanoseconds: u64,
    /// Every finger the platform put on the screen for this action, in order. Empty for an action
    /// that never touches it (keys, typing into a focused field, hardware buttons).
    pub touches: Vec<PerformedTouch>,
}

impl PlatformActionResult {
    /// The same result, its resolution saying how the element was found.
    #[must_use]
    pub fn matched(mut self, kind: ElementMatchKind) -> Self {
        self.resolution = self.resolution.map(|r| r.matched(kind));
        self
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct ActionTiming {
    pub queue_nanoseconds: u64,
    pub resolution_nanoseconds: u64,
    pub dispatch_nanoseconds: u64,
    pub total_nanoseconds: u64,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ActionReceipt {
    pub action_id: String,
    pub device_id: DeviceId,
    pub session_id: String,
    pub generation: u64,
    pub sequence: u64,
    pub kind: InputActionKind,
    pub scope: InputScope,
    pub outcome: InputOutcome,
    pub action: InputActionSummary,
    pub resolution: Option<InputResolution>,
    pub timing: ActionTiming,
    pub synchronization: Option<Box<SynchronizationResult>>,
    /// What the field held after an element `type` or `fill` (a clear included), from the
    /// completion's final snapshot. Absent for every other kind, and when the completion did not
    /// read Perception. Reported, never judged: an input mask may format the text.
    pub typed_field: Option<TypedFieldReading>,
    /// What `scroll_into_view` scrolled before the action. Absent when it was not asked.
    pub scroll: Option<ScrollOutcome>,
    /// The device's reader when the action ran: with it on, a physical gesture was the reader's to
    /// interpret (a tap focuses). Absent on a device without a reader.
    pub screen_reader: Option<ScreenReaderState>,
}
