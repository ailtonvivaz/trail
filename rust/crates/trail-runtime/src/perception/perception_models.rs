//! The domain model of a UI snapshot: platform nodes, elements and the snapshot itself.

use serde::Serialize;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};

pub use trail_api::{
    PerceptionClippedField, PerceptionElementOffscreen as PerceptionOffscreenSide, PerceptionLayer,
    PerceptionProjection, PerceptionQuality, PerceptionRole,
};

use super::PerceptionReadiness;
use crate::application_context::ApplicationPresence;
use crate::input::{ElementAccessibilityHint, FRAME_TOLERANCE, ScreenReaderState};
use crate::screen::{ScreenGeometry, ScreenPoint, ScreenRect};
use crate::synchronization::ObservationReference;
use crate::text::{is_blank_scalar, is_control_scalar, trimmed};

pub mod perception_limits {
    pub const MAXIMUM_NODES: usize = 10_000;
    pub const MAXIMUM_APPLICATION_ID_BYTES: usize = 255;
    pub const MAXIMUM_PLATFORM_ROLE_BYTES: usize = 255;
    pub const MAXIMUM_TEXT_BYTES: usize = 16 * 1_024;
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize)]
#[non_exhaustive]
pub struct PerceptionRequest {
    #[serde(rename = "applicationId")]
    pub application_id: String,
}

impl PerceptionRequest {
    pub fn new(application_id: impl Into<String>) -> TrailResult<Self> {
        let application_id = application_id.into();
        let valid = trimmed(&application_id) == application_id
            && !application_id.is_empty()
            && application_id.len() <= perception_limits::MAXIMUM_APPLICATION_ID_BYTES
            && !application_id.chars().any(|c| is_blank_scalar(c) || is_control_scalar(c));
        if !valid {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Perception requires a valid application identifier.",
            ));
        }
        Ok(Self { application_id })
    }
}

/// One node as a platform provider reports it. A provider sets the optional facts it observed on
/// the value `new` returns; `normalized` then applies the rules that tie them together.
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct PlatformPerceptionNode {
    pub index: usize,
    pub parent_index: Option<usize>,
    pub role: PerceptionRole,
    pub platform_role: String,
    pub accessibility_identifier: Option<String>,
    pub label: Option<String>,
    pub title: Option<String>,
    pub value: Option<String>,
    pub placeholder: Option<String>,
    pub frame_in_screen_points: ScreenRect,
    pub enabled: bool,
    pub focused: Option<bool>,
    pub selected: Option<bool>,
    /// Heading and check state as the platform reports them; `None` = not observed. They never
    /// enter `stable_id` or sibling identity, so a runner that starts observing them cannot
    /// invalidate a saved identity. `checked` is state and enters the snapshot fingerprint like
    /// `selected` (a switch tap must read as a change); `heading`/`checkable` stay out of it.
    pub heading: Option<bool>,
    pub checkable: Option<bool>,
    /// Present only on a checkable node.
    pub checked: Option<bool>,
    /// Owner of a system surface drawn over the application (Android: the dialog's package; iOS:
    /// `com.apple.springboard`). Only on a `window` node: that window's subtree is the system UI,
    /// ordinary elements the agent reads and targets like the app's own. Descriptive only, like the
    /// semantic flags: never part of identity.
    pub system_owner: Option<String>,
    /// Scroll semantics as the platform reports them; `None` = not observed. Android: whether the
    /// node is scrollable and which scroll actions it offers now (the end of a list drops the
    /// action). iOS: only `scrollable` (an `AXScrollArea`), never `can_scroll_*`. Descriptive like
    /// the semantic flags: never part of `stable_id` nor the fingerprint (a scroll already moves
    /// frames).
    pub scrollable: Option<bool>,
    pub can_scroll_forward: Option<bool>,
    pub can_scroll_backward: Option<bool>,
    /// Where the platform itself would activate the element. Input uses it; it is not part of the
    /// public snapshot, the fingerprint or `stable_id`.
    pub activation_point_in_screen_points: Option<ScreenPoint>,
    /// Accessibility help used to recognize text that the platform folds into this control.
    pub accessibility_hint: Option<ElementAccessibilityHint>,
}

impl PlatformPerceptionNode {
    pub fn new(
        index: usize,
        parent_index: Option<usize>,
        role: PerceptionRole,
        platform_role: impl Into<String>,
        frame_in_screen_points: ScreenRect,
        enabled: bool,
    ) -> Self {
        Self {
            index,
            parent_index,
            role,
            platform_role: platform_role.into(),
            accessibility_identifier: None,
            label: None,
            title: None,
            value: None,
            placeholder: None,
            frame_in_screen_points,
            enabled,
            focused: None,
            selected: None,
            heading: None,
            checkable: None,
            checked: None,
            system_owner: None,
            scrollable: None,
            can_scroll_forward: None,
            can_scroll_backward: None,
            activation_point_in_screen_points: None,
            accessibility_hint: None,
        }
    }

    /// `checked` only on a checkable node, `system_owner` only on a window, and an activation point
    /// only when it is a point of the element.
    #[must_use]
    pub fn normalized(mut self) -> Self {
        self.checked = self.checked.filter(|_| self.checkable == Some(true));
        self.system_owner = self.system_owner.filter(|_| self.role == PerceptionRole::Window);
        self.activation_point_in_screen_points =
            activation_point(self.activation_point_in_screen_points, &self.frame_in_screen_points);
        self
    }
}

/// A platform's activation point, when it is a point of the element. Some report one that is not
/// (a React Native text field answers `(0, 0)` while it is being edited): that point lies in
/// whatever is drawn at the screen's corner, and a tap there would be refused as covered by a bar
/// the element never touches. Such a point is no activation point, and input touches the center of
/// the frame, as it does where the platform reports none.
fn activation_point(point: Option<ScreenPoint>, frame: &ScreenRect) -> Option<ScreenPoint> {
    let point = point?;
    let slack = FRAME_TOLERANCE;
    let outside = point.x < frame.x - slack
        || point.x > frame.x + frame.width + slack
        || point.y < frame.y - slack
        || point.y > frame.y + frame.height + slack;
    if !outside {
        return Some(point);
    }
    (!frame.is_empty()).then(|| frame.center())
}

#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct PlatformPerceptionObservation {
    pub application_id: String,
    pub geometry: ScreenGeometry,
    pub nodes: Vec<PlatformPerceptionNode>,
    /// A hit-test found a control from another process outside the app tree.
    pub external_control: bool,
    pub truncated: bool,
    pub truncation_reason: Option<String>,
    /// Whether the software keyboard is on screen; `None` when the platform cannot tell.
    pub keyboard_visible: Option<bool>,
}

impl PlatformPerceptionObservation {
    /// A complete read; set the other facts on the value.
    pub fn new(
        application_id: impl Into<String>,
        geometry: ScreenGeometry,
        nodes: Vec<PlatformPerceptionNode>,
    ) -> Self {
        Self {
            application_id: application_id.into(),
            geometry,
            nodes,
            external_control: false,
            truncated: false,
            truncation_reason: None,
            keyboard_visible: None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[non_exhaustive]
pub struct PerceptionElement {
    #[serde(rename = "elementId")]
    pub element_id: String,
    #[serde(rename = "stableId")]
    pub stable_id: String,
    #[serde(rename = "parentElementId", skip_serializing_if = "Option::is_none")]
    pub parent_element_id: Option<String>,
    pub index: usize,
    pub depth: usize,
    pub role: PerceptionRole,
    #[serde(rename = "platformRole")]
    pub platform_role: String,
    #[serde(rename = "accessibilityIdentifier", skip_serializing_if = "Option::is_none")]
    pub accessibility_identifier: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub placeholder: Option<String>,
    #[serde(rename = "frameInScreenPoints")]
    pub frame_in_screen_points: ScreenRect,
    pub enabled: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub focused: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selected: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub heading: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub checkable: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub checked: Option<bool>,
    /// See `PlatformPerceptionNode::system_owner`.
    #[serde(rename = "systemOwner", skip_serializing_if = "Option::is_none")]
    pub system_owner: Option<String>,
    /// See `PlatformPerceptionNode::scrollable`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub scrollable: Option<bool>,
    #[serde(rename = "canScrollForward", skip_serializing_if = "Option::is_none")]
    pub can_scroll_forward: Option<bool>,
    #[serde(rename = "canScrollBackward", skip_serializing_if = "Option::is_none")]
    pub can_scroll_backward: Option<bool>,
    /// Carried for input grounding only; never encoded.
    #[serde(skip)]
    pub activation_point_in_screen_points: Option<ScreenPoint>,
    /// Input grounding metadata, excluded from encoded snapshots and element identity.
    #[serde(skip)]
    pub accessibility_hint: Option<ElementAccessibilityHint>,
    /// Agent projection only: the text fields it cut for display (`AgentTextClip`). The canonical
    /// snapshot never cuts, so this is always `None` there.
    #[serde(rename = "clippedFields", skip_serializing_if = "Option::is_none")]
    pub clipped_fields: Option<Vec<PerceptionClippedField>>,
    /// Agent projection with the `offscreen` layer only: the side of the viewport the element lies
    /// past. It is there, but a tap needs a scroll first.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub offscreen: Option<PerceptionOffscreenSide>,
    /// Agent projection only: what is drawn over the control's activation point ("keyboard", "tab
    /// bar", or the cover's name). A tap now would land there (the tap refuses it).
    #[serde(rename = "coveredBy", skip_serializing_if = "Option::is_none")]
    pub covered_by: Option<String>,
}

impl PerceptionElement {
    pub(crate) fn from_node(node: PlatformPerceptionNode, depth: usize, stable_id: String) -> Self {
        let node = node.normalized();
        Self {
            element_id: format!("node-{}", node.index),
            stable_id,
            parent_element_id: node.parent_index.map(|p| format!("node-{p}")),
            index: node.index,
            depth,
            role: node.role,
            platform_role: node.platform_role,
            accessibility_identifier: node.accessibility_identifier,
            label: node.label,
            title: node.title,
            value: node.value,
            placeholder: node.placeholder,
            frame_in_screen_points: node.frame_in_screen_points,
            enabled: node.enabled,
            focused: node.focused,
            selected: node.selected,
            heading: node.heading,
            checkable: node.checkable,
            checked: node.checked,
            system_owner: node.system_owner,
            scrollable: node.scrollable,
            can_scroll_forward: node.can_scroll_forward,
            can_scroll_backward: node.can_scroll_backward,
            activation_point_in_screen_points: node.activation_point_in_screen_points,
            accessibility_hint: node.accessibility_hint,
            clipped_fields: None,
            offscreen: None,
            covered_by: None,
        }
    }
}

/// Content scrolled out of the viewport, summarized for the agent: never an element, never a
/// target, only a nudge to scroll toward it.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize)]
pub struct PerceptionOffscreenHint {
    pub side: PerceptionOffscreenSide,
    /// Distinct useful elements on that side (texts, plus interactive elements without text).
    pub count: usize,
    /// Up to `AgentPerceptionProjector::MAXIMUM_OFFSCREEN_LABELS` distinct texts, in document
    /// order, cut like element text.
    pub labels: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[non_exhaustive]
pub struct PerceptionSnapshot {
    #[serde(rename = "snapshotId")]
    pub snapshot_id: String,
    pub projection: PerceptionProjection,
    #[serde(rename = "deviceId")]
    pub device_id: DeviceId,
    #[serde(rename = "applicationId")]
    pub application_id: String,
    pub geometry: ScreenGeometry,
    pub quality: PerceptionQuality,
    /// Advisory only. The explicit snapshot response can explain a missing external control.
    #[serde(skip)]
    pub external_control: bool,
    pub truncated: bool,
    #[serde(rename = "truncationReason", skip_serializing_if = "Option::is_none")]
    pub truncation_reason: Option<String>,
    #[serde(rename = "omittedElementCount")]
    pub omitted_element_count: usize,
    /// Whether the software keyboard is on screen; `None` when the platform cannot tell. iOS says so
    /// because per-element focus is only proven for text fields. In the agent projection its keys
    /// never enter `elements` (they would spend the element budget on letters): type with
    /// `type`/`pressKey`.
    #[serde(rename = "keyboardVisible", skip_serializing_if = "Option::is_none")]
    pub keyboard_visible: Option<bool>,
    /// Whether the screen has finished arriving: a `settled` wait closes only on `ready`.
    pub readiness: PerceptionReadiness,
    pub elements: Vec<PerceptionElement>,
    /// Agent projection only: useful content outside the viewport, by side. `None` when none.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub offscreen: Option<Vec<PerceptionOffscreenHint>>,
    /// The application's presence when an explicit snapshot read it; `None` on snapshots taken
    /// inside an action or a wait. Mapped to the wire by hand.
    #[serde(skip)]
    pub presence: Option<ApplicationPresence>,
    /// The device's screen reader when an explicit snapshot read it; `None` inside an action or a
    /// wait, on a platform without a reader, or when the read failed.
    #[serde(skip)]
    pub screen_reader: Option<ScreenReaderState>,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    #[serde(rename = "mutationSequence")]
    pub mutation_sequence: u64,
    #[serde(rename = "capturedAtMonotonicNanoseconds")]
    pub captured_at_monotonic_nanoseconds: u64,
    #[serde(rename = "semanticFingerprint")]
    pub semantic_fingerprint: String,
}

impl PerceptionSnapshot {
    /// This snapshot, read while the application had `presence` and the device's reader was
    /// `screen_reader`.
    #[must_use]
    pub fn reading(mut self, presence: Option<ApplicationPresence>, screen_reader: Option<ScreenReaderState>) -> Self {
        self.presence = presence;
        self.screen_reader = screen_reader;
        self
    }

    pub fn reference(&self) -> ObservationReference {
        ObservationReference {
            snapshot_id: self.snapshot_id.clone(),
            device_id: self.device_id.clone(),
            application_id: self.application_id.clone(),
            session_id: self.session_id.clone(),
            generation: self.generation,
            mutation_sequence: self.mutation_sequence,
            semantic_fingerprint: self.semantic_fingerprint.clone(),
        }
    }
}
