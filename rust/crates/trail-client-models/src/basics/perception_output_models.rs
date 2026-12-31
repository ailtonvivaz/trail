//! What is on the screen, as elements.

use serde::{Deserialize, Serialize};

use super::{
    ApplicationPresence, ObservationReference, ResponseMetadata, ScreenGeometry, ScreenReaderState, ScreenRect,
};

crate::wire_enum! {
    /// A part of the screen the agent snapshot leaves out unless asked for: lean by default, the app
    /// on screen.
    PerceptionLayer {
        // The software keyboard's keys and rows.
        Keyboard => "keyboard",
        // Elements past the viewport, as elements with their side instead of the summary hints.
        Offscreen => "offscreen",
    }
}

crate::wire_enum! {
    PerceptionRole {
        Application => "application",
        Window => "window",
        Button => "button",
        Text => "text",
        TextField => "textField",
        SecureTextField => "secureTextField",
        TextArea => "textArea",
        Switch => "switch",
        Slider => "slider",
        Link => "link",
        Image => "image",
        List => "list",
        ListItem => "listItem",
        ScrollView => "scrollView",
        NavigationBar => "navigationBar",
        TabBar => "tabBar",
        Tab => "tab",
        SearchField => "searchField",
        Picker => "picker",
        ProgressIndicator => "progressIndicator",
        Keyboard => "keyboard",
        Key => "key",
        Menu => "menu",
        MenuItem => "menuItem",
        Other => "other",
    }
}

crate::wire_enum! {
    PerceptionQuality {
        Complete => "complete",
        Truncated => "truncated",
    }
}

crate::wire_enum! {
    /// Whether the screen has finished arriving. A `settled` wait closes only on `ready`; at its
    /// timeout it answers `timedOut` with this screen. `change` ignores it.
    PerceptionReadiness {
        Ready => "ready",
        Loading => "loading",
        Blank => "blank",
        Transitioning => "transitioning",
    }
}

crate::wire_enum! {
    /// The element-shape contract a snapshot satisfies.
    ///
    /// `canonical` elements form one pre-order tree rooted at `node-0`. `agent` elements are the
    /// flat, re-indexed list projected by Trail Runtime for agent protocols: no parent links, depth
    /// zero, and grounding only through `stable_id`.
    PerceptionProjection {
        Canonical => "canonical",
        Agent => "agent",
    }
}

crate::wire_enum! {
    /// A text field of [`PerceptionElement`] the agent projection may cut.
    PerceptionClippedField {
        PlatformRole => "platformRole",
        Label => "label",
        Title => "title",
        Value => "value",
        Placeholder => "placeholder",
    }
}

crate::wire_enum! {
    PerceptionOffscreenSide {
        Above => "above",
        Below => "below",
        Left => "left",
        Right => "right",
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PerceptionElement {
    #[serde(rename = "elementId")]
    pub element_id: String,
    #[serde(rename = "stableId")]
    pub stable_id: String,
    #[serde(rename = "parentElementId", skip_serializing_if = "Option::is_none")]
    pub parent_element_id: Option<String>,
    pub index: i64,
    pub depth: i64,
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
    /// Absent = not observed. Never part of `stable_id` or the fingerprint.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub heading: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub checkable: Option<bool>,
    /// Present only when `checkable` is true.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub checked: Option<bool>,
    /// Only on a `window`: the owner of the system UI in that window (Android dialog package, iOS
    /// `com.apple.springboard`).
    #[serde(rename = "systemOwner", skip_serializing_if = "Option::is_none")]
    pub system_owner: Option<String>,
    /// The element scrolls its content. Absent = not observed. Never part of `stable_id` or the
    /// fingerprint.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub scrollable: Option<bool>,
    /// Android only: the container offers a forward scroll now (down or right); `false` at the end of
    /// the list. Absent = not observed.
    #[serde(rename = "canScrollForward", skip_serializing_if = "Option::is_none")]
    pub can_scroll_forward: Option<bool>,
    /// Android only: the container offers a backward scroll now (up or left).
    #[serde(rename = "canScrollBackward", skip_serializing_if = "Option::is_none")]
    pub can_scroll_backward: Option<bool>,
    /// Agent projection only: the text fields cut for display (80 characters, ending in `…`). A query
    /// may use the whole text or exactly the cut form.
    #[serde(rename = "clippedFields", skip_serializing_if = "Option::is_none")]
    pub clipped_fields: Option<Vec<PerceptionClippedField>>,
    /// Agent projection with the `offscreen` layer: the side of the viewport the element lies past; a
    /// tap needs a scroll first.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub offscreen: Option<PerceptionOffscreenSide>,
    /// Agent projection: what is drawn over the control's activation point ("keyboard", "tab bar", or
    /// the cover's name). A tap now is refused.
    #[serde(rename = "coveredBy", skip_serializing_if = "Option::is_none")]
    pub covered_by: Option<String>,
}

/// Useful content outside the viewport on one side (agent projection). Never an element and never a
/// target: scroll toward it, then perceive again.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct PerceptionOffscreenHint {
    pub side: PerceptionOffscreenSide,
    pub count: i64,
    /// Up to five distinct texts in document order.
    pub labels: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PerceptionSnapshot {
    #[serde(rename = "snapshotId")]
    pub snapshot_id: String,
    pub projection: PerceptionProjection,
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "applicationId")]
    pub application_id: String,
    pub geometry: ScreenGeometry,
    pub quality: PerceptionQuality,
    pub truncated: bool,
    #[serde(rename = "truncationReason", skip_serializing_if = "Option::is_none")]
    pub truncation_reason: Option<String>,
    #[serde(rename = "externalControlHint", skip_serializing_if = "Option::is_none")]
    pub external_control_hint: Option<String>,
    #[serde(rename = "omittedElementCount")]
    pub omitted_element_count: i64,
    /// Whether the software keyboard is on screen; absent when the platform cannot tell.
    #[serde(rename = "keyboardVisible", skip_serializing_if = "Option::is_none")]
    pub keyboard_visible: Option<bool>,
    /// Whether the screen has finished arriving; absent when unknown.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub readiness: Option<PerceptionReadiness>,
    pub elements: Vec<PerceptionElement>,
    /// Agent projection only: off-screen content by side. Absent when none.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub offscreen: Option<Vec<PerceptionOffscreenHint>>,
    /// Explicit snapshot only: the application's presence when it was read.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub presence: Option<ApplicationPresence>,
    /// Explicit snapshot only: the device's screen reader when it was read.
    #[serde(rename = "screenReader", skip_serializing_if = "Option::is_none")]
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
    pub metadata: ResponseMetadata,
}

impl PerceptionSnapshot {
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
