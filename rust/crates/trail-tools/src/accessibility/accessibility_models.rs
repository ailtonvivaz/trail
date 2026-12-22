//! What a provider captures of the screen reader's view, and the results read through a Session.

use serde::{Deserialize, Serialize};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{NormalizedPoint, ScreenGeometry, ScreenPoint, ScreenRect};

use super::AccessibilityTreeDocument;
use crate::wire;

pub mod accessibility_limits {
    pub const MAXIMUM_NODE_COUNT: usize = 3_000;
    pub const MAXIMUM_DEPTH: usize = 60;
    pub const SECURE_TEXT_FIELD_TRAIT_BIT: u64 = 1 << 24;
    /// `UIAccessibilityTraitHeader`. Printed from the iOS SDK (Xcode 27.2, 65536) and proven in
    /// controlled AXPTranslator captures on Xcode 26.2 (`DesktopIOSAccessibilityTraits`).
    pub const HEADER_TRAIT_BIT: u64 = 1 << 16;
    /// `UIAccessibilityTraitToggleButton` (iOS 17+). Printed from the iOS SDK (Xcode 27.2,
    /// 9007199254740992) and proven in the same AXPTranslator captures as `HEADER_TRAIT_BIT`.
    pub const TOGGLE_BUTTON_TRAIT_BIT: u64 = 1 << 53;
}

fn mismatch(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::ProtocolMismatch, message)
}

fn non_empty(value: Option<String>) -> Option<String> {
    value.filter(|value| !value.is_empty())
}

/// One VoiceOver-facing accessibility element as observed from AccessibilityPlatformTranslation.
///
/// Nodes are emitted in platform pre-order. `parent_index` and `depth` preserve the declared AX
/// hierarchy without borrowing Perception's identity, fingerprint or role vocabulary.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
#[non_exhaustive]
pub struct AccessibilityNode {
    pub index: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub parent_index: Option<usize>,
    pub depth: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub role: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub subrole: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub identifier: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub help: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub placeholder: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub role_description: Option<String>,
    #[serde(
        default,
        deserialize_with = "wire::optional_rect",
        skip_serializing_if = "Option::is_none"
    )]
    pub frame_in_screen_points: Option<ScreenRect>,
    /// Where UIKit itself would tap to activate this element. The centre of
    /// `frame_in_screen_points` is not a substitute: on a settings row the frame covers the whole
    /// row and its centre lands on the label, where a tap does nothing. `None` when the element
    /// exposes no activation point.
    #[serde(
        default,
        deserialize_with = "wire::optional_point",
        skip_serializing_if = "Option::is_none"
    )]
    pub activation_point_in_screen_points: Option<ScreenPoint>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub focused: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selected: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub traits_raw: Option<u64>,
    pub secure: bool,
    /// Semantic flags read from the platform. `None` means the source did not observe them (old
    /// Android, an iOS node without traits); `false` is only ever an observation. They describe
    /// the element and never take part in any identity.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub heading: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub checkable: Option<bool>,
    /// Present only on a checkable node.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub checked: Option<bool>,
    /// Bundle identifier or package that owns the element (iOS: the AX element's process;
    /// Android: `AccessibilityNodeInfo.packageName`). `None` when the source did not name it.
    #[serde(rename = "applicationID", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    /// The platform's own class or role name when it is not already `role`/`subrole` (Android
    /// class name). The canonical tree shows it as `nativeRole` in `detail=full`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub native_role: Option<String>,
}

/// What an [`AccessibilityNode`] is made from: the position, and everything else unreported.
#[derive(Debug, Clone, Default)]
pub struct AccessibilityNodeInit {
    pub index: usize,
    pub parent_index: Option<usize>,
    pub depth: usize,
    pub role: Option<String>,
    pub subrole: Option<String>,
    pub label: Option<String>,
    pub identifier: Option<String>,
    pub value: Option<String>,
    pub help: Option<String>,
    pub placeholder: Option<String>,
    pub role_description: Option<String>,
    pub frame_in_screen_points: Option<ScreenRect>,
    pub activation_point_in_screen_points: Option<ScreenPoint>,
    pub enabled: Option<bool>,
    pub focused: Option<bool>,
    pub selected: Option<bool>,
    pub traits_raw: Option<u64>,
    pub secure: bool,
    pub heading: Option<bool>,
    pub checkable: Option<bool>,
    pub checked: Option<bool>,
    pub application_id: Option<String>,
    pub native_role: Option<String>,
}

impl AccessibilityNode {
    pub fn new(init: AccessibilityNodeInit) -> TrailResult<Self> {
        if !(init.depth <= accessibility_limits::MAXIMUM_DEPTH
            && init.parent_index.is_none_or(|parent| parent < init.index))
        {
            return Err(mismatch("Accessibility node hierarchy is invalid."));
        }
        if init.secure && init.value.is_some() {
            return Err(mismatch(
                "Secure accessibility nodes must not expose a value.",
            ));
        }
        if init.checked.is_some() && init.checkable != Some(true) {
            return Err(mismatch(
                "Only a checkable accessibility node can be checked.",
            ));
        }
        Ok(Self {
            index: init.index,
            parent_index: init.parent_index,
            depth: init.depth,
            role: init.role,
            subrole: init.subrole,
            label: init.label,
            identifier: init.identifier,
            value: init.value,
            help: init.help,
            placeholder: init.placeholder,
            role_description: init.role_description,
            frame_in_screen_points: init.frame_in_screen_points,
            activation_point_in_screen_points: init.activation_point_in_screen_points,
            enabled: init.enabled,
            focused: init.focused,
            selected: init.selected,
            traits_raw: init.traits_raw,
            secure: init.secure,
            heading: init.heading,
            checkable: init.checkable,
            checked: init.checked,
            application_id: non_empty(init.application_id),
            native_role: non_empty(init.native_role),
        })
    }

    /// The same node owned by `application_id`. Providers that learn the owner after the walk
    /// (iOS resolves a process to its bundle once per process) attach it here.
    pub fn with_application_id(&self, application_id: Option<String>) -> Self {
        let mut copy = self.clone();
        copy.application_id = non_empty(application_id);
        copy
    }
}

#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct AccessibilityTreePayload {
    pub geometry: ScreenGeometry,
    pub nodes: Vec<AccessibilityNode>,
    /// Frontmost application the capture belongs to (bundle identifier or package), when known.
    pub application_id: Option<String>,
    /// `node_limit`, `depth_limit` or `probe_limit` when a bound cut the tree; `None` when
    /// complete.
    pub truncation_reason: Option<String>,
    /// Where the system keyboard is drawn, when the platform identified it apart from this tree
    /// (iOS: the keyboard container of the automation view, read only with keys on screen); `None`
    /// when no keyboard is up or the source did not tell. The keyboard's unnamed parts in this
    /// tree are the ones inside it.
    pub keyboard_frame: Option<ScreenRect>,
}

impl AccessibilityTreePayload {
    pub fn new(
        geometry: ScreenGeometry,
        nodes: Vec<AccessibilityNode>,
        application_id: Option<String>,
        truncation_reason: Option<String>,
        keyboard_frame: Option<ScreenRect>,
    ) -> TrailResult<Self> {
        if nodes.is_empty() || nodes.len() > accessibility_limits::MAXIMUM_NODE_COUNT {
            return Err(mismatch(
                "Accessibility tree must contain a bounded non-empty node list.",
            ));
        }
        Ok(Self {
            geometry,
            nodes,
            application_id: non_empty(application_id),
            truncation_reason,
            keyboard_frame,
        })
    }
}

/// One canonical accessibility tree read through one finite device Session.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AccessibilityTreeResult {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub document: AccessibilityTreeDocument,
}

#[derive(Debug, Clone, PartialEq)]
pub struct AccessibilityHitTestPayload {
    pub geometry: ScreenGeometry,
    pub node: Option<AccessibilityNode>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AccessibilityHitTestResult {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    #[serde(with = "wire::normalized_point")]
    pub point: NormalizedPoint,
    #[serde(deserialize_with = "wire::geometry")]
    pub geometry: ScreenGeometry,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub node: Option<AccessibilityNode>,
}
