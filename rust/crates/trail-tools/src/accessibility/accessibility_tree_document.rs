//! The canonical accessibility tree as it is returned: nested, normalized, the same on iOS and
//! Android.

use std::collections::HashSet;

use serde::{Deserialize, Serialize};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{ScreenGeometry, perception_limits};

use crate::wire;

/// How much of the canonical accessibility tree a read returns.
///
/// `standard` is for accessibility consumers that read meaning: empty wrapper groups are collapsed
/// (and counted), unnamed and non-signal iOS trait bits and `nativeRole` are left out. `full` keeps
/// the whole hierarchy and every platform name, and adds the screen geometry.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AccessibilityTreeDetail {
    #[default]
    Standard,
    Full,
}

impl AccessibilityTreeDetail {
    pub const ALL: [Self; 2] = [Self::Standard, Self::Full];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Standard => "standard",
            Self::Full => "full",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

/// A part of the screen the tree leaves out unless asked for (the default is lean: the app the user
/// acts on, since these are rarely needed).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AccessibilityTreeLayer {
    /// The software keyboard: its container, keys and the rows beside it.
    Keyboard,
    /// Elements whose whole branch is off screen (iOS vends scrolled-away content).
    Offscreen,
    /// The system's own chrome over another app: the status bar (SpringBoard on iOS, SystemUI on
    /// Android). A system alert in front is the frontmost application and always shows.
    System,
}

impl AccessibilityTreeLayer {
    pub const ALL: [Self; 3] = [Self::Keyboard, Self::Offscreen, Self::System];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Keyboard => "keyboard",
            Self::Offscreen => "offscreen",
            Self::System => "system",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
#[non_exhaustive]
pub struct AccessibilityTreeOptions {
    pub detail: AccessibilityTreeDetail,
    /// Keep only elements owned by this bundle identifier or package; `None` keeps the whole
    /// screen.
    pub application_id: Option<String>,
    /// The layers to keep beside the lean default.
    pub layers: HashSet<AccessibilityTreeLayer>,
}

impl AccessibilityTreeOptions {
    pub fn new(
        detail: AccessibilityTreeDetail,
        application_id: Option<String>,
        layers: HashSet<AccessibilityTreeLayer>,
    ) -> TrailResult<Self> {
        if let Some(application_id) = &application_id
            && (application_id.is_empty()
                || application_id.len() > perception_limits::MAXIMUM_APPLICATION_ID_BYTES)
        {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Accessibility tree application filter must be a non-empty identifier.",
            ));
        }
        Ok(Self {
            detail,
            application_id,
            layers,
        })
    }

    /// `detail=standard`, the lean default: no keyboard, nothing off screen, no system chrome.
    pub fn standard() -> Self {
        Self::default()
    }
}

/// Canonical element role, the same vocabulary on iOS and Android.
///
/// Separate from `PerceptionRole` on purpose: the accessibility tree describes what the screen
/// reader exposes and never borrows Perception's identity or vocabulary.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AccessibilityElementRole {
    Application,
    Window,
    Group,
    Button,
    Link,
    Text,
    TextField,
    SearchField,
    Image,
    Switch,
    Checkbox,
    RadioButton,
    Slider,
    Picker,
    ProgressIndicator,
    List,
    Cell,
    Tab,
    TabBar,
    ScrollView,
    WebView,
    Keyboard,
    Key,
    Other,
}

impl AccessibilityElementRole {
    pub const ALL: [Self; 24] = [
        Self::Application,
        Self::Window,
        Self::Group,
        Self::Button,
        Self::Link,
        Self::Text,
        Self::TextField,
        Self::SearchField,
        Self::Image,
        Self::Switch,
        Self::Checkbox,
        Self::RadioButton,
        Self::Slider,
        Self::Picker,
        Self::ProgressIndicator,
        Self::List,
        Self::Cell,
        Self::Tab,
        Self::TabBar,
        Self::ScrollView,
        Self::WebView,
        Self::Keyboard,
        Self::Key,
        Self::Other,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Application => "application",
            Self::Window => "window",
            Self::Group => "group",
            Self::Button => "button",
            Self::Link => "link",
            Self::Text => "text",
            Self::TextField => "textField",
            Self::SearchField => "searchField",
            Self::Image => "image",
            Self::Switch => "switch",
            Self::Checkbox => "checkbox",
            Self::RadioButton => "radioButton",
            Self::Slider => "slider",
            Self::Picker => "picker",
            Self::ProgressIndicator => "progressIndicator",
            Self::List => "list",
            Self::Cell => "cell",
            Self::Tab => "tab",
            Self::TabBar => "tabBar",
            Self::ScrollView => "scrollView",
            Self::WebView => "webView",
            Self::Keyboard => "keyboard",
            Self::Key => "key",
            Self::Other => "other",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

/// Element frame relative to the viewport (`ScreenGeometry::viewport_in_screen_points`), rounded
/// to four decimals. An element partly off screen keeps its real extent, so a value can fall
/// outside `0...1`; that is information (scroll content), not an error.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct AccessibilityNormalizedFrame {
    #[serde(serialize_with = "wire::number")]
    pub x: f64,
    #[serde(serialize_with = "wire::number")]
    pub y: f64,
    #[serde(serialize_with = "wire::number")]
    pub width: f64,
    #[serde(serialize_with = "wire::number")]
    pub height: f64,
}

/// Viewport size in screen points.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct AccessibilityScreenSize {
    #[serde(serialize_with = "wire::number")]
    pub width: f64,
    #[serde(serialize_with = "wire::number")]
    pub height: f64,
}

/// One element of the canonical tree. Keys that are `None`, empty or default are left out.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AccessibilityTreeElement {
    /// `e<index>`: the element's position in the source pre-order, the same in every detail level
    /// and filter of one capture, so two reads of one generation can be correlated.
    pub id: String,
    pub role: AccessibilityElementRole,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hint: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub placeholder: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub role_description: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub identifier: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub frame: Option<AccessibilityNormalizedFrame>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub traits: Vec<String>,
    /// 1-based position in the screen reader's linear order; only on elements the reader stops at.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reading_order: Option<usize>,
    /// Owning bundle identifier or package, only when it differs from the document's.
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    /// The platform's own role: iOS `AXRole[/AXSubrole]`, Android class name. `detail=full` only.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub native_role: Option<String>,
    /// The `id` of the control drawn over the point that would activate this one (a button under
    /// the tab bar, a field under the keyboard): a tap here lands there. Same rule as the tap's
    /// `covered` refusal. A cover the document leaves out is named by its layer: `keyboard`,
    /// `system` or `offscreen`. Absent when nothing covers it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub covered_by: Option<String>,
    /// The side of the viewport the element lies past, when the `offscreen` layer keeps it: it is
    /// in the tree but a tap needs a scroll first. Absent when on screen.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub offscreen: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub children: Vec<AccessibilityTreeElement>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AccessibilityTreeDocument {
    pub schema_version: u32,
    /// `ios` or `android`.
    pub platform: String,
    /// The frontmost application (bundle identifier or package), when the source names it.
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    pub detail: AccessibilityTreeDetail,
    pub screen: AccessibilityScreenSize,
    /// Traits the source could observe on this capture; see the trait vocabulary.
    pub observed_traits: Vec<String>,
    /// Elements in the document, at every depth.
    pub element_count: usize,
    /// Empty wrapper groups `standard` removed (their children moved up). Absent when none.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub collapsed_elements: Option<usize>,
    /// Elements left out because their whole branch is off screen (center outside the viewport,
    /// 1% tolerance; iOS vends scrolled-away list content). The `offscreen` layer keeps them.
    /// Absent when none.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub offscreen_elements: Option<usize>,
    /// Elements of the keyboard left out (the `keyboard` layer keeps them). Absent when none.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub keyboard_elements: Option<usize>,
    /// Elements of the system chrome left out (the `system` layer keeps them). Absent when none.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub system_elements: Option<usize>,
    /// The layers this document keeps beside the lean default; absent when none.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub layers: Option<Vec<AccessibilityTreeLayer>>,
    /// The application filter applied and how many elements it removed. Absent without a filter.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub filter: Option<AccessibilityTreeFilterSummary>,
    /// Why the source stopped early (`node_limit`, `depth_limit`, `probe_limit`). Absent when the
    /// capture is complete.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub truncation: Option<String>,
    /// Trail screen geometry, `detail=full` only (Desktop overlays need origin and orientation).
    #[serde(
        default,
        deserialize_with = "wire::optional_geometry",
        skip_serializing_if = "Option::is_none"
    )]
    pub geometry: Option<ScreenGeometry>,
    pub elements: Vec<AccessibilityTreeElement>,
}

impl AccessibilityTreeDocument {
    pub const CURRENT_SCHEMA_VERSION: u32 = 1;
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AccessibilityTreeFilterSummary {
    #[serde(rename = "applicationId")]
    pub application_id: String,
    pub excluded_elements: usize,
}
