//! What a client asks a device to do with touch, keys and buttons, and the receipt of it.

use std::collections::BTreeSet;

use serde::ser::SerializeMap;
use serde::{Deserialize, Serialize, Serializer};

use super::support::{is_blank_scalar, is_control_scalar, trimmed};
use super::{
    ElementMatchKind, PerceptionRole, ResponseMetadata, ScreenGeometry, ScreenReaderState,
    ScreenRect, ScrollOutcome, SynchronizationResult, TrailClientError, TrailClientErrorCode,
    TrailErrorDetail,
};

/// Durations a gesture takes when the caller names none: one table, so `trail input` and the MCP
/// `tap`, `swipe` and `drag` press, swipe and drag the same way.
pub struct InputDefaults;

impl InputDefaults {
    pub const LONG_PRESS_MILLISECONDS: u64 = 650;
    pub const SWIPE_MILLISECONDS: u64 = 300;
    pub const DRAG_HOLD_MILLISECONDS: u64 = 500;
    pub const DRAG_MOVE_MILLISECONDS: u64 = 500;
    pub const BUTTON_HOLD_MILLISECONDS: u64 = 100;
}

pub struct InputLimits;

impl InputLimits {
    pub const MAXIMUM_TEXT_BYTES: usize = 16 * 1_024;
    pub const MAXIMUM_SELECTOR_BYTES: usize = 16 * 1_024;
    pub const MAXIMUM_APPLICATION_ID_BYTES: usize = 255;
    pub const MAXIMUM_DURATION_MILLISECONDS: u64 = 10_000;
}

fn invalid(message: &str) -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::InvalidArgument, message)
}

fn invalid_field(message: &str, field: &str) -> TrailClientError {
    invalid(message).with_details(vec![TrailErrorDetail::new("field", field)])
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(try_from = "PointSource")]
#[non_exhaustive]
pub struct NormalizedPoint {
    #[serde(serialize_with = "crate::numbers")]
    pub x: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub y: f64,
}

#[derive(Deserialize)]
struct PointSource {
    x: f64,
    y: f64,
}

impl TryFrom<PointSource> for NormalizedPoint {
    type Error = TrailClientError;

    fn try_from(source: PointSource) -> Result<Self, Self::Error> {
        Self::new(source.x, source.y)
    }
}

impl NormalizedPoint {
    pub fn new(x: f64, y: f64) -> Result<Self, TrailClientError> {
        if !((0.0..=1.0).contains(&x) && (0.0..=1.0).contains(&y)) {
            return Err(invalid(
                "Normalized input coordinates must be finite values in 0...1.",
            ));
        }
        Ok(Self { x, y })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(try_from = "DurationSource")]
#[non_exhaustive]
pub struct InputDuration {
    pub milliseconds: u64,
}

#[derive(Deserialize)]
struct DurationSource {
    milliseconds: u64,
}

impl TryFrom<DurationSource> for InputDuration {
    type Error = TrailClientError;

    fn try_from(source: DurationSource) -> Result<Self, Self::Error> {
        Self::new(source.milliseconds)
    }
}

impl InputDuration {
    pub fn new(milliseconds: u64) -> Result<Self, TrailClientError> {
        if milliseconds > InputLimits::MAXIMUM_DURATION_MILLISECONDS {
            return Err(invalid("Input duration exceeds the 10 second limit."));
        }
        Ok(Self { milliseconds })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Deserialize)]
#[serde(try_from = "ApplicationTargetSource")]
pub enum ApplicationTarget {
    Foreground,
    Identifier(String),
}

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "lowercase")]
enum ApplicationTargetSource {
    Foreground,
    Identifier { identifier: String },
}

impl TryFrom<ApplicationTargetSource> for ApplicationTarget {
    type Error = TrailClientError;

    fn try_from(source: ApplicationTargetSource) -> Result<Self, Self::Error> {
        match source {
            ApplicationTargetSource::Foreground => Ok(Self::Foreground),
            ApplicationTargetSource::Identifier { identifier } => Self::identifier(identifier),
        }
    }
}

impl Serialize for ApplicationTarget {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(None)?;
        match self {
            Self::Foreground => map.serialize_entry("kind", "foreground")?,
            Self::Identifier(identifier) => {
                map.serialize_entry("kind", "identifier")?;
                map.serialize_entry("identifier", identifier)?;
            }
        }
        map.end()
    }
}

impl ApplicationTarget {
    /// A target by application identifier, validated.
    pub fn identifier(identifier: impl Into<String>) -> Result<Self, TrailClientError> {
        let identifier = identifier.into();
        Self::validate(&identifier)?;
        Ok(Self::Identifier(identifier))
    }

    pub fn validate(value: &str) -> Result<(), TrailClientError> {
        if trimmed(value) != value
            || value.is_empty()
            || value.len() > InputLimits::MAXIMUM_APPLICATION_ID_BYTES
            || value
                .chars()
                .any(|c| is_blank_scalar(c) || is_control_scalar(c))
        {
            return Err(invalid(
                "Application target requires a valid application identifier.",
            ));
        }
        Ok(())
    }
}

/// Every field narrows the same set (logical AND): `accessibility_identifier` exact, `label` exact
/// accessibility label, `value` free text (an exact identifier first, else label, title, value or
/// placeholder), `role`; `index` then picks the n-th match in document order.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(try_from = "ElementQuerySource")]
#[non_exhaustive]
pub struct ElementQuery {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(
        rename = "accessibilityIdentifier",
        skip_serializing_if = "Option::is_none"
    )]
    pub accessibility_identifier: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub role: Option<PerceptionRole>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub index: Option<i64>,
    /// The reference a snapshot gave the element: `e23`, also written `@e23`. It names that element
    /// of the last snapshot shown for the device, whatever its text or identifier.
    #[serde(rename = "elementId", skip_serializing_if = "Option::is_none")]
    pub element_id: Option<String>,
}

/// What an [`ElementQuery`] is built from, before it is checked.
#[derive(Debug, Clone, Default, Deserialize)]
pub struct ElementQuerySource {
    pub value: Option<String>,
    pub label: Option<String>,
    #[serde(rename = "accessibilityIdentifier")]
    pub accessibility_identifier: Option<String>,
    pub role: Option<PerceptionRole>,
    pub index: Option<i64>,
    #[serde(rename = "elementId")]
    pub element_id: Option<String>,
}

impl TryFrom<ElementQuerySource> for ElementQuery {
    type Error = TrailClientError;

    fn try_from(source: ElementQuerySource) -> Result<Self, Self::Error> {
        Self::new(source)
    }
}

impl ElementQuery {
    pub fn new(source: ElementQuerySource) -> Result<Self, TrailClientError> {
        let ElementQuerySource {
            value,
            label,
            accessibility_identifier,
            role,
            index,
            mut element_id,
        } = source;
        if value.is_none()
            && label.is_none()
            && accessibility_identifier.is_none()
            && role.is_none()
            && element_id.is_none()
        {
            return Err(invalid(
                "An element query requires a value, label, accessibility identifier, role, or element reference.",
            ));
        }
        if let Some(reference) = element_id.take() {
            let bare = reference.strip_prefix('@').unwrap_or(&reference);
            let count = bare.chars().count();
            let well_formed = (2..=7).contains(&count)
                && bare.starts_with('e')
                && bare.chars().skip(1).all(char::is_numeric);
            if !well_formed {
                return Err(invalid_field(
                    "An element reference looks like e23 (or @e23), as the snapshot shows it.",
                    "elementId",
                ));
            }
            element_id = Some(bare.to_owned());
        }
        for (field, candidate) in [
            ("value", &value),
            ("label", &label),
            ("accessibilityIdentifier", &accessibility_identifier),
        ] {
            let Some(text) = candidate else { continue };
            if text.is_empty()
                || text.len() > InputLimits::MAXIMUM_SELECTOR_BYTES
                || text.chars().any(is_control_scalar)
            {
                return Err(invalid_field(
                    "Element selector is empty, oversized, or contains control characters.",
                    field,
                ));
            }
        }
        if index.is_some_and(|index| index < 0) {
            return Err(invalid("Element query index must be zero or greater."));
        }
        Ok(Self {
            value,
            label,
            accessibility_identifier,
            role,
            index,
            element_id,
        })
    }
}

crate::wire_enum! {
    InputKey {
        Return => "return",
        DeleteBackward => "deleteBackward",
        Tab => "tab",
        Escape => "escape",
        Space => "space",
        ArrowUp => "arrowUp",
        ArrowDown => "arrowDown",
        ArrowLeft => "arrowLeft",
        ArrowRight => "arrowRight",
    }
}

crate::wire_enum! {
    /// A modifier held around a key (`press_key`).
    InputKeyModifier {
        Shift => "shift",
        Control => "control",
        Option => "option",
        Command => "command",
    }
}

crate::wire_enum! {
    /// A physical button on the device body.
    HardwareButton {
        VolumeUp => "volumeUp",
        VolumeDown => "volumeDown",
        Power => "power",
        Action => "action",
        CameraControl => "cameraControl",
    }
}

crate::wire_enum! {
    /// One edge of a hardware button press; a `down` stays held until its `up`.
    HardwareButtonPhase {
        Down => "down",
        Up => "up",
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
    PressKey {
        key: InputKey,
        modifiers: BTreeSet<InputKeyModifier>,
    },
    Home,
    Back {
        best_effort: bool,
    },
    AppSwitcher,
    Shake,
    /// A finite press: down, `hold`, up.
    PressButton {
        button: HardwareButton,
        hold: InputDuration,
    },
    /// Two to five fingers at once (one through five for [`MultiTouchGesture::Paths`]).
    MultiTouch(MultiTouchGesture),
}

/// Several fingers on the screen at once. The daemon resolves the finger geometry.
#[derive(Debug, Clone, PartialEq)]
pub enum MultiTouchGesture {
    /// `fingers` fingers side by side, down and up together at `point`.
    Tap {
        point: NormalizedPoint,
        fingers: i64,
    },
    /// `fingers` fingers side by side moving together from `from` to `to`.
    Swipe {
        from: NormalizedPoint,
        to: NormalizedPoint,
        fingers: i64,
        duration: InputDuration,
    },
    /// Fingers on a circle around `center`, its radius multiplied by `scale` (above 1 spreads)
    /// while the circle turns by `degrees` (positive is clockwise on screen). A rotation is a pinch
    /// with scale 1; at least one of the two must change.
    Pinch {
        center: NormalizedPoint,
        scale: f64,
        degrees: f64,
        fingers: i64,
        duration: InputDuration,
    },
    /// Each finger from `from[i]` to `to[i]`, together, in a straight line.
    Paths {
        from: Vec<NormalizedPoint>,
        to: Vec<NormalizedPoint>,
        duration: InputDuration,
    },
}

impl MultiTouchGesture {
    pub const MAXIMUM_FINGERS: i64 = 5;
}

/// The multi-finger gestures that can aim at an element: the fingers go around its center. A swipe
/// has no element target.
#[derive(Debug, Clone, PartialEq)]
pub enum ElementMultiTouch {
    /// `fingers` fingers side by side tapping the element's center.
    Tap { fingers: i64 },
    /// A pinch around the element's center (see [`MultiTouchGesture::Pinch`]).
    Pinch {
        scale: f64,
        degrees: f64,
        fingers: i64,
        duration: InputDuration,
    },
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
    /// Replaces the field's whole value; an empty `text` clears it. The receipt's `typed_field`
    /// echoes what the field holds afterwards, never compared with `text` (a mask may format it).
    Fill {
        application: ApplicationTarget,
        query: ElementQuery,
        text: String,
    },
    /// Several fingers around the element's center; the element resolves exactly as for `Tap`.
    MultiTouch {
        application: ApplicationTarget,
        query: ElementQuery,
        gesture: ElementMultiTouch,
    },
}

#[derive(Debug, Clone, PartialEq)]
pub enum InputAction {
    Physical(PhysicalInputAction),
    Element(ElementInputAction),
}

crate::wire_enum! {
    InputActionKind {
        Tap => "tap",
        DoubleTap => "doubleTap",
        LongPress => "longPress",
        Swipe => "swipe",
        Drag => "drag",
        Type => "type",
        Fill => "fill",
        PressKey => "pressKey",
        Home => "home",
        Back => "back",
        AppSwitcher => "appSwitcher",
        Shake => "shake",
        PressButton => "pressButton",
        Pinch => "pinch",
        MultiTouch => "multiTouch",
    }
}

crate::wire_enum! {
    InputScope {
        Physical => "physical",
        Element => "element",
    }
}

crate::wire_enum! {
    InputOutcome {
        Performed => "performed",
    }
}

crate::wire_enum! {
    InputResolutionMethod {
        ExplicitPoint => "explicitPoint",
        NativeElement => "nativeElement",
        LiveResolvedPoint => "liveResolvedPoint",
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InputActionSummary {
    pub kind: InputActionKind,
    pub scope: InputScope,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub application: Option<ApplicationTarget>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub query: Option<ElementQuery>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub point: Option<NormalizedPoint>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub end_point: Option<NormalizedPoint>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub duration_milliseconds: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hold_duration_milliseconds: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub key: Option<InputKey>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub button: Option<HardwareButton>,
    /// Modifiers held around `key`, in [`InputKeyModifier::ALL`] order; absent for a bare key.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub modifiers: Option<Vec<InputKeyModifier>>,
    #[serde(rename = "textUTF8ByteCount", skip_serializing_if = "Option::is_none")]
    pub text_utf8_byte_count: Option<i64>,
    /// Fingers on the screen together; absent for a single-finger or fingerless action.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub finger_count: Option<i64>,
}

impl InputActionSummary {
    pub fn new(kind: InputActionKind, scope: InputScope) -> Self {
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

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InputResolution {
    pub method: InputResolutionMethod,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub point: Option<NormalizedPoint>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub end_point: Option<NormalizedPoint>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub frame_in_screen_points: Option<ScreenRect>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub geometry: Option<ScreenGeometry>,
    /// How the element query found its element: exact, or the tolerant fallback.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub matched_by: Option<ElementMatchKind>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ActionTiming {
    pub queue_nanoseconds: u64,
    pub resolution_nanoseconds: u64,
    pub dispatch_nanoseconds: u64,
    pub total_nanoseconds: u64,
}

/// What the field held after an element `type` or `fill` (a clear included), read from the
/// completion's final snapshot. A secure field is recognized and never echoed. Reported, never
/// judged: an input mask may format the text.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TypedFieldReading {
    /// The field's content, a showing placeholder reported as empty, cut to 512 characters ending
    /// in `…` when longer. Absent for a secure field.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    pub secure: bool,
    pub clipped: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ActionReceipt {
    #[serde(rename = "actionId")]
    pub action_id: String,
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    pub sequence: u64,
    pub kind: InputActionKind,
    pub scope: InputScope,
    pub outcome: InputOutcome,
    pub action: InputActionSummary,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub resolution: Option<InputResolution>,
    pub timing: ActionTiming,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub synchronization: Option<SynchronizationResult>,
    /// Present only for an element `type` or `fill` whose completion read Perception.
    #[serde(rename = "typedField", skip_serializing_if = "Option::is_none")]
    pub typed_field: Option<TypedFieldReading>,
    /// What `scroll_into_view` scrolled before the action.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub scroll: Option<ScrollOutcome>,
    /// The device's screen reader when the action ran. With it on, a physical gesture was the
    /// reader's to interpret: a tap focuses. Absent on a device without a reader.
    #[serde(rename = "screenReader", skip_serializing_if = "Option::is_none")]
    pub screen_reader: Option<ScreenReaderState>,
    pub metadata: ResponseMetadata,
}

impl InputAction {
    /// Checks what the action asks for against the limits of the protocol.
    pub fn validated(&self) -> Result<(), TrailClientError> {
        match self {
            Self::Physical(action) => match action {
                PhysicalInputAction::Tap { .. }
                | PhysicalInputAction::DoubleTap { .. }
                | PhysicalInputAction::PressKey { .. }
                | PhysicalInputAction::Home
                | PhysicalInputAction::Back { .. }
                | PhysicalInputAction::AppSwitcher
                | PhysicalInputAction::Shake
                | PhysicalInputAction::PressButton { .. } => Ok(()),
                PhysicalInputAction::LongPress { duration, .. } => {
                    require_at_least(*duration, 250, "duration")
                }
                PhysicalInputAction::Swipe { from, to, duration } => {
                    require_distinct(from, to)?;
                    require_at_least(*duration, 50, "duration")
                }
                PhysicalInputAction::Drag {
                    from,
                    to,
                    move_duration,
                    ..
                } => {
                    require_distinct(from, to)?;
                    require_at_least(*move_duration, 50, "moveDuration")
                }
                PhysicalInputAction::TypeFocused { text } => validate_text(text),
                PhysicalInputAction::MultiTouch(gesture) => validate_gesture(gesture),
            },
            Self::Element(action) => match action {
                ElementInputAction::Tap { application, .. }
                | ElementInputAction::DoubleTap { application, .. } => {
                    validate_application(application)
                }
                ElementInputAction::LongPress {
                    application,
                    duration,
                    ..
                } => {
                    validate_application(application)?;
                    require_at_least(*duration, 250, "duration")
                }
                ElementInputAction::Type {
                    application, text, ..
                } => {
                    validate_application(application)?;
                    validate_text(text)
                }
                ElementInputAction::Fill {
                    application, text, ..
                } => {
                    validate_application(application)?;
                    // Empty is the clear.
                    if text.len() > InputLimits::MAXIMUM_TEXT_BYTES {
                        return Err(invalid("Fill text must contain 0...16384 UTF-8 bytes."));
                    }
                    Ok(())
                }
                ElementInputAction::MultiTouch {
                    application,
                    gesture,
                    ..
                } => {
                    validate_application(application)?;
                    match gesture {
                        ElementMultiTouch::Tap { fingers } => {
                            require_fingers(*fingers, 2, MultiTouchGesture::MAXIMUM_FINGERS)
                        }
                        ElementMultiTouch::Pinch {
                            scale,
                            degrees,
                            fingers,
                            duration,
                        } => validate_pinch(*scale, *degrees, *fingers, *duration),
                    }
                }
            },
        }
    }
}

fn validate_gesture(gesture: &MultiTouchGesture) -> Result<(), TrailClientError> {
    let maximum = MultiTouchGesture::MAXIMUM_FINGERS;
    match gesture {
        MultiTouchGesture::Tap { fingers, .. } => require_fingers(*fingers, 2, maximum),
        MultiTouchGesture::Swipe {
            from,
            to,
            fingers,
            duration,
        } => {
            require_fingers(*fingers, 2, maximum)?;
            require_distinct(from, to)?;
            require_at_least(*duration, 50, "duration")
        }
        MultiTouchGesture::Pinch {
            scale,
            degrees,
            fingers,
            duration,
            ..
        } => validate_pinch(*scale, *degrees, *fingers, *duration),
        MultiTouchGesture::Paths { from, to, duration } => {
            require_fingers(from.len() as i64, 1, maximum)?;
            if from.len() != to.len() {
                return Err(invalid_field(
                    "Multi-touch paths need as many end points as start points.",
                    "to",
                ));
            }
            require_at_least(*duration, 50, "duration")
        }
    }
}

fn validate_pinch(
    scale: f64,
    degrees: f64,
    fingers: i64,
    duration: InputDuration,
) -> Result<(), TrailClientError> {
    require_fingers(fingers, 2, MultiTouchGesture::MAXIMUM_FINGERS)?;
    if !(0.1..=10.0).contains(&scale) {
        return Err(invalid_field(
            "Pinch scale must be within 0.1...10.",
            "scale",
        ));
    }
    if !(-720.0..=720.0).contains(&degrees) {
        return Err(invalid_field(
            "Pinch rotation must be within -720...720 degrees.",
            "degrees",
        ));
    }
    if scale == 1.0 && degrees == 0.0 {
        return Err(invalid_field(
            "A pinch must change the scale (not 1) or turn by a non-zero angle.",
            "scale",
        ));
    }
    require_at_least(duration, 50, "duration")
}

fn require_fingers(count: i64, lower: i64, upper: i64) -> Result<(), TrailClientError> {
    if !(lower..=upper).contains(&count) {
        return Err(invalid_field(
            &format!("Finger count must be within {lower}...{upper}."),
            "fingers",
        ));
    }
    Ok(())
}

fn validate_text(text: &str) -> Result<(), TrailClientError> {
    if text.is_empty() || text.len() > InputLimits::MAXIMUM_TEXT_BYTES {
        return Err(invalid("Input text must contain 1...16384 UTF-8 bytes."));
    }
    Ok(())
}

fn validate_application(application: &ApplicationTarget) -> Result<(), TrailClientError> {
    match application {
        ApplicationTarget::Identifier(value) => ApplicationTarget::validate(value),
        ApplicationTarget::Foreground => Ok(()),
    }
}

fn require_at_least(
    duration: InputDuration,
    minimum: u64,
    field: &str,
) -> Result<(), TrailClientError> {
    if duration.milliseconds < minimum {
        return Err(invalid_field(
            "Input duration is below the supported minimum.",
            field,
        ));
    }
    Ok(())
}

fn require_distinct(from: &NormalizedPoint, to: &NormalizedPoint) -> Result<(), TrailClientError> {
    if from == to {
        return Err(invalid(
            "Swipe and drag require distinct start and end points.",
        ));
    }
    Ok(())
}
