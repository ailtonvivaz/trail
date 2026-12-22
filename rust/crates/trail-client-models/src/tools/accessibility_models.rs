//! The accessibility tree, hit tests, settings and service restart.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use trail_api as api;

use crate::basics::{invalid_output, is_canonical_identifier, screen_rect, wire_metadata};
use crate::{
    NormalizedPoint, ResponseMetadata, ScreenGeometry, ScreenPoint, ScreenRect, TrailClientError,
    TrailClientErrorCode,
};

pub struct AccessibilityLimits;

impl AccessibilityLimits {
    pub const MAXIMUM_NODE_COUNT: i64 = 3_000;
    pub const MAXIMUM_DEPTH: i64 = 60;
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AccessibilityNode {
    pub index: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub parent_index: Option<i64>,
    pub depth: i64,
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
    #[serde(skip_serializing_if = "Option::is_none")]
    pub frame_in_screen_points: Option<ScreenRect>,
    /// Where UIKit itself would tap to activate this element — `AXActivationPoint`. The center of
    /// `frame_in_screen_points` is not a substitute: on a settings row the frame covers the whole
    /// row and its center lands on the label, where a tap does nothing.
    #[serde(skip_serializing_if = "Option::is_none")]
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
    /// Absent = not observed; `false` is only an observation.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub heading: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub checkable: Option<bool>,
    /// Present only when `checkable` is true.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub checked: Option<bool>,
}

crate::wire_enum! {
    /// A part of the screen the accessibility tree leaves out unless asked for: the default is lean,
    /// the app the user acts on, on screen.
    AccessibilityTreeLayer {
        // The software keyboard and the rows beside it.
        Keyboard => "keyboard",
        // Elements whose whole branch lies past the viewport; each says which side.
        Offscreen => "offscreen",
        // The system's chrome over another app (the status bar).
        System => "system",
    }
}

crate::wire_enum! {
    /// How much of the canonical accessibility tree a read returns.
    AccessibilityTreeDetail {
        // Empty wrapper groups collapsed and counted; no `nativeRole`, no unnamed or non-signal iOS
        // trait bits, no geometry.
        Standard => "standard",
        // The whole hierarchy and every platform name, plus the screen geometry.
        Full => "full",
    }
}

crate::wire_enum! {
    /// Canonical element role, the same vocabulary on iOS and Android.
    AccessibilityElementRole {
        Application => "application",
        Window => "window",
        Group => "group",
        Button => "button",
        Link => "link",
        Text => "text",
        TextField => "textField",
        SearchField => "searchField",
        Image => "image",
        Switch => "switch",
        Checkbox => "checkbox",
        RadioButton => "radioButton",
        Slider => "slider",
        Picker => "picker",
        ProgressIndicator => "progressIndicator",
        List => "list",
        Cell => "cell",
        Tab => "tab",
        TabBar => "tabBar",
        ScrollView => "scrollView",
        WebView => "webView",
        Keyboard => "keyboard",
        Key => "key",
        Other => "other",
    }
}

/// Frame relative to the viewport, four decimals; may fall outside 0...1 for off-screen content.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct AccessibilityNormalizedFrame {
    #[serde(serialize_with = "crate::numbers")]
    pub x: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub y: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub width: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub height: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct AccessibilityScreenSize {
    #[serde(serialize_with = "crate::numbers")]
    pub width: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub height: f64,
}

/// One element of the canonical tree. Absent, empty and default keys are left out of the JSON.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AccessibilityTreeElement {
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
    /// True traits only; see `AccessibilityTreeResult::observed_traits`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub traits: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reading_order: Option<i64>,
    /// Owning bundle identifier or package, only when it differs from the document's.
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    /// `detail=full` only: iOS `AXRole[/AXSubrole]`, Android class name.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub native_role: Option<String>,
    /// The `id` of the control drawn over the point that would activate this one (a button under
    /// the tab bar, a field under the keyboard): a tap here lands there. Same rule as the tap's
    /// `target_covered` refusal. Absent when nothing covers it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub covered_by: Option<String>,
    /// `above`, `below`, `left` or `right` when the `offscreen` layer keeps an element past the
    /// viewport: a tap needs a scroll first. Absent when on screen.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub offscreen: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub children: Vec<AccessibilityTreeElement>,
}

impl AccessibilityTreeElement {
    /// An element with only its identity and role.
    pub fn new(id: impl Into<String>, role: AccessibilityElementRole) -> Self {
        Self {
            id: id.into(),
            role,
            label: None,
            value: None,
            hint: None,
            placeholder: None,
            role_description: None,
            identifier: None,
            frame: None,
            traits: Vec::new(),
            reading_order: None,
            application_id: None,
            native_role: None,
            covered_by: None,
            offscreen: None,
            children: Vec::new(),
        }
    }

    /// This element and every descendant, in document (pre-)order.
    pub fn flattened(&self) -> Vec<&Self> {
        let mut elements = vec![self];
        elements.extend(self.children.iter().flat_map(Self::flattened));
        elements
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct AccessibilityTreeFilterSummary {
    #[serde(rename = "applicationId")]
    pub application_id: String,
    #[serde(rename = "excludedElements")]
    pub excluded_elements: i64,
}

/// The canonical, generic accessibility tree: nested, normalized, one trait vocabulary on iOS and
/// Android.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AccessibilityTreeResult {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    pub schema_version: i64,
    /// `ios` or `android`.
    pub platform: String,
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    pub detail: AccessibilityTreeDetail,
    pub screen: AccessibilityScreenSize,
    /// A trait missing from an element is false when listed here and unknown when not.
    pub observed_traits: Vec<String>,
    pub element_count: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub collapsed_elements: Option<i64>,
    /// Elements left out because their whole branch is off screen; absent when none.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub offscreen_elements: Option<i64>,
    /// Keyboard elements left out; absent when none.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub keyboard_elements: Option<i64>,
    /// System chrome elements left out; absent when none.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub system_elements: Option<i64>,
    /// The layers kept beside the lean default; absent when none.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub layers: Option<Vec<AccessibilityTreeLayer>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub filter: Option<AccessibilityTreeFilterSummary>,
    /// `node_limit`, `depth_limit` or `probe_limit`; absent when the capture is complete.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub truncation: Option<String>,
    /// `detail=full` only.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub geometry: Option<ScreenGeometry>,
    pub elements: Vec<AccessibilityTreeElement>,
    pub metadata: ResponseMetadata,
}

impl AccessibilityTreeResult {
    /// Every element in document (pre-)order.
    pub fn flattened_elements(&self) -> Vec<&AccessibilityTreeElement> {
        self.elements
            .iter()
            .flat_map(AccessibilityTreeElement::flattened)
            .collect()
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AccessibilityHitTestResult {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    pub point: NormalizedPoint,
    pub geometry: ScreenGeometry,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub node: Option<AccessibilityNode>,
    pub metadata: ResponseMetadata,
}

crate::wire_enum! {
    AccessibilitySettingsReadMode {
        Fast => "fast",
        Full => "full",
    }
}

crate::wire_enum! {
    /// Every accessibility setting key in canonical order (`ALL`). A device's catalog lists only the
    /// ones its platform has; values are that platform's own steps (iOS `L`, Android `1.15x`),
    /// never translated.
    AccessibilitySettingKey {
        Appearance => "appearance",
        TextSize => "text-size",
        DisplaySize => "display-size",
        BoldText => "bold-text",
        IncreaseContrast => "increase-contrast",
        ReduceMotion => "reduce-motion",
        ReduceTransparency => "reduce-transparency",
        ButtonShapes => "button-shapes",
        InvertColors => "invert-colors",
        ColorFilter => "color-filter",
    }
}

impl AccessibilitySettingKey {
    pub const CATALOG_ORDER: &'static [Self] = Self::ALL;

    pub fn is_fast_host_setting(self) -> bool {
        matches!(
            self,
            Self::Appearance | Self::TextSize | Self::IncreaseContrast
        )
    }

    /// Whether `keys` is a duplicate-free subsequence of the canonical order.
    pub fn is_canonical(keys: &[Self]) -> bool {
        let mut remaining = Self::CATALOG_ORDER.iter();
        keys.iter()
            .all(|key| remaining.by_ref().any(|candidate| candidate == key))
    }
}

crate::wire_enum! {
    AccessibilitySettingKind {
        Toggle => "toggle",
        Choice => "choice",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AccessibilitySettingDescriptor {
    pub key: AccessibilitySettingKey,
    pub kind: AccessibilitySettingKind,
    pub accepted_values: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct AccessibilitySettingState {
    pub key: AccessibilitySettingKey,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    pub supported: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct AccessibilitySettingsResult {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    pub mode: AccessibilitySettingsReadMode,
    pub catalog: Vec<AccessibilitySettingDescriptor>,
    pub settings: Vec<AccessibilitySettingState>,
    pub metadata: ResponseMetadata,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct AccessibilitySettingMutationResult {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    pub previous: AccessibilitySettingState,
    pub current: AccessibilitySettingState,
    pub metadata: ResponseMetadata,
}

/// The restart of the device's accessibility service: `recovered` says whether the service
/// answered again within the wait, `elapsed_milliseconds` how long the restart took.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct AccessibilityServiceRestartResult {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    pub recovered: bool,
    #[serde(rename = "elapsedMilliseconds")]
    pub elapsed_milliseconds: i64,
    pub metadata: ResponseMetadata,
}

fn screen_point(source: &api::ScreenPoint) -> Result<ScreenPoint, TrailClientError> {
    if !(source.x.is_finite() && source.y.is_finite()) {
        return Err(invalid_output("screenPoint"));
    }
    Ok(ScreenPoint {
        x: source.x,
        y: source.y,
    })
}

/// A Session generation, which starts at one.
fn session_generation(value: i64) -> Option<u64> {
    u64::try_from(value)
        .ok()
        .filter(|generation| *generation > 0)
}

/// The generation of an answer about a device and its Session.
fn response_generation(
    device_id: &str,
    session_id: &str,
    generation: i64,
    field: &str,
) -> Result<u64, TrailClientError> {
    match session_generation(generation) {
        Some(generation) if is_canonical_identifier(device_id) && !session_id.is_empty() => {
            Ok(generation)
        }
        _ => Err(invalid_output(field)),
    }
}

fn tree_element(
    source: api::AccessibilityTreeElement,
    depth: i64,
    count: &mut i64,
) -> Result<AccessibilityTreeElement, TrailClientError> {
    let role = AccessibilityElementRole::from_raw(source.role.as_str());
    let (true, Some(role)) = (
        depth <= AccessibilityLimits::MAXIMUM_DEPTH
            && source.reading_order.is_none_or(|order| order >= 1),
        role,
    ) else {
        return Err(invalid_output("accessibilityTree.element"));
    };
    *count += 1;
    let children = source
        .children
        .unwrap_or_default()
        .into_iter()
        .map(|child| tree_element(child, depth + 1, count))
        .collect::<Result<_, _>>()?;
    Ok(AccessibilityTreeElement {
        id: source.id,
        role,
        label: source.label,
        value: source.value,
        hint: source.hint,
        placeholder: source.placeholder,
        role_description: source.role_description,
        identifier: source.identifier,
        frame: source.frame.map(|frame| AccessibilityNormalizedFrame {
            x: frame.x,
            y: frame.y,
            width: frame.width,
            height: frame.height,
        }),
        traits: source
            .traits
            .unwrap_or_default()
            .iter()
            .map(|item| item.as_str().to_owned())
            .collect(),
        reading_order: source.reading_order,
        application_id: source.application_id,
        native_role: source.native_role,
        covered_by: source.covered_by,
        offscreen: source.offscreen.map(|side| side.as_str().to_owned()),
        children,
    })
}

impl TryFrom<api::AccessibilityTreeResponse> for AccessibilityTreeResult {
    type Error = TrailClientError;

    fn try_from(source: api::AccessibilityTreeResponse) -> Result<Self, Self::Error> {
        let invalid = || invalid_output("accessibilityTree.response");
        let generation = response_generation(
            &source.device_id,
            &source.session_id,
            source.generation,
            "accessibilityTree.response",
        )?;
        let detail =
            AccessibilityTreeDetail::from_raw(source.detail.as_str()).ok_or_else(invalid)?;
        if !(source.schema_version == 1
            && source.screen.width > 0.0
            && source.screen.height > 0.0
            && (0..=AccessibilityLimits::MAXIMUM_NODE_COUNT).contains(&source.element_count))
        {
            return Err(invalid());
        }
        let mut count = 0;
        let elements = source
            .elements
            .into_iter()
            .map(|element| tree_element(element, 0, &mut count))
            .collect::<Result<Vec<_>, _>>()?;
        if count != source.element_count {
            return Err(invalid_output("accessibilityTree.elementCount"));
        }
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            schema_version: source.schema_version,
            platform: source.platform.as_str().to_owned(),
            application_id: source.application_id,
            detail,
            screen: AccessibilityScreenSize {
                width: source.screen.width,
                height: source.screen.height,
            },
            observed_traits: source
                .observed_traits
                .iter()
                .map(|item| item.as_str().to_owned())
                .collect(),
            element_count: source.element_count,
            collapsed_elements: source.collapsed_elements,
            offscreen_elements: source.offscreen_elements,
            keyboard_elements: source.keyboard_elements,
            system_elements: source.system_elements,
            layers: source.layers.map(|layers| {
                layers
                    .iter()
                    .filter_map(|layer| AccessibilityTreeLayer::from_raw(layer.as_str()))
                    .collect()
            }),
            filter: source.filter.map(|filter| AccessibilityTreeFilterSummary {
                application_id: filter.application_id,
                excluded_elements: filter.excluded_elements,
            }),
            truncation: source.truncation.map(|limit| limit.as_str().to_owned()),
            geometry: source.geometry.map(ScreenGeometry::try_from).transpose()?,
            elements,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<api::AccessibilityNode> for AccessibilityNode {
    type Error = TrailClientError;

    fn try_from(source: api::AccessibilityNode) -> Result<Self, Self::Error> {
        let valid = source.index >= 0
            && (0..=AccessibilityLimits::MAXIMUM_DEPTH).contains(&source.depth)
            && source
                .parent_index
                .is_none_or(|parent| parent >= 0 && parent < source.index)
            && !(source.secure && source.value.is_some())
            && (source.checked.is_none() || source.checkable == Some(true));
        if !valid {
            return Err(invalid_output("accessibilityNode"));
        }
        let traits_raw = source
            .traits_raw
            .map(|raw| {
                u64::try_from(raw).map_err(|_| invalid_output("accessibilityNode.traitsRaw"))
            })
            .transpose()?;
        Ok(Self {
            index: source.index,
            parent_index: source.parent_index,
            depth: source.depth,
            role: source.role,
            subrole: source.subrole,
            label: source.label,
            identifier: source.identifier,
            value: source.value,
            help: source.help,
            placeholder: source.placeholder,
            role_description: source.role_description,
            frame_in_screen_points: source
                .frame_in_screen_points
                .map(|rect| screen_rect(rect, false))
                .transpose()?,
            activation_point_in_screen_points: source
                .activation_point_in_screen_points
                .as_ref()
                .map(screen_point)
                .transpose()?,
            enabled: source.enabled,
            focused: source.focused,
            selected: source.selected,
            traits_raw,
            secure: source.secure,
            heading: source.heading,
            checkable: source.checkable,
            checked: source.checked,
        })
    }
}

impl TryFrom<api::AccessibilityHitTestResponse> for AccessibilityHitTestResult {
    type Error = TrailClientError;

    fn try_from(source: api::AccessibilityHitTestResponse) -> Result<Self, Self::Error> {
        let generation = response_generation(
            &source.device_id,
            &source.session_id,
            source.generation,
            "accessibilityHitTest.response",
        )?;
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            point: NormalizedPoint::new(source.point.x, source.point.y)?,
            geometry: source.geometry.try_into()?,
            node: source.node.map(AccessibilityNode::try_from).transpose()?,
            metadata: wire_metadata(source.metadata),
        })
    }
}

fn setting_descriptor(
    source: api::AccessibilitySettingDescriptor,
) -> Result<AccessibilitySettingDescriptor, TrailClientError> {
    let key = AccessibilitySettingKey::from_raw(source.key.as_str());
    let kind = AccessibilitySettingKind::from_raw(source.kind.as_str());
    let unique = source
        .accepted_values
        .iter()
        .collect::<std::collections::BTreeSet<_>>()
        .len()
        == source.accepted_values.len();
    let (Some(key), Some(kind), true) = (key, kind, unique) else {
        return Err(invalid_output("accessibilitySettingDescriptor"));
    };
    Ok(AccessibilitySettingDescriptor {
        key,
        kind,
        accepted_values: source.accepted_values,
        note: source.note,
    })
}

fn setting_state(
    source: api::AccessibilitySettingState,
) -> Result<AccessibilitySettingState, TrailClientError> {
    let key = AccessibilitySettingKey::from_raw(source.key.as_str());
    let consistent =
        source.supported == source.value.is_some() && (source.supported || source.reason.is_some());
    let (Some(key), true) = (key, consistent) else {
        return Err(invalid_output("accessibilitySettingState"));
    };
    Ok(AccessibilitySettingState {
        key,
        value: source.value,
        supported: source.supported,
        reason: source.reason,
    })
}

impl TryFrom<api::AccessibilitySettingsResponse> for AccessibilitySettingsResult {
    type Error = TrailClientError;

    fn try_from(source: api::AccessibilitySettingsResponse) -> Result<Self, Self::Error> {
        let generation = response_generation(
            &source.device_id,
            &source.session_id,
            source.generation,
            "accessibilitySettings.response",
        )?;
        let mode = AccessibilitySettingsReadMode::from_raw(source.mode.as_str())
            .ok_or_else(|| invalid_output("accessibilitySettings.response"))?;
        let catalog = source
            .catalog
            .into_iter()
            .map(setting_descriptor)
            .collect::<Result<Vec<_>, _>>()?;
        let settings = source
            .settings
            .into_iter()
            .map(setting_state)
            .collect::<Result<Vec<_>, _>>()?;
        // The catalog is the device platform's: its settings only, in canonical order.
        let catalog_keys: Vec<_> = catalog.iter().map(|entry| entry.key).collect();
        let expected_keys: Vec<_> = catalog_keys
            .iter()
            .copied()
            .filter(|key| mode != AccessibilitySettingsReadMode::Fast || key.is_fast_host_setting())
            .collect();
        if catalog_keys.is_empty()
            || !AccessibilitySettingKey::is_canonical(&catalog_keys)
            || !settings.iter().map(|state| state.key).eq(expected_keys)
        {
            return Err(invalid_output("accessibilitySettings.catalog"));
        }
        let accepted: BTreeMap<_, _> = catalog
            .iter()
            .map(|entry| (entry.key, &entry.accepted_values))
            .collect();
        let states_fit = settings.iter().all(|state| {
            state.supported == state.value.is_some()
                && state.value.as_ref().map_or(!state.supported, |value| {
                    accepted
                        .get(&state.key)
                        .is_some_and(|values| values.contains(value))
                })
                && (state.supported || state.reason.is_some())
        });
        if !states_fit {
            return Err(invalid_output("accessibilitySettings.state"));
        }
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            mode,
            catalog,
            settings,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<api::AccessibilitySettingMutationResponse> for AccessibilitySettingMutationResult {
    type Error = TrailClientError;

    fn try_from(source: api::AccessibilitySettingMutationResponse) -> Result<Self, Self::Error> {
        let generation = response_generation(
            &source.device_id,
            &source.session_id,
            source.generation,
            "accessibilitySettingMutation.response",
        )?;
        let previous = setting_state(source.previous)?;
        let current = setting_state(source.current)?;
        if !(previous.key == current.key
            && previous.supported
            && current.supported
            && current.value.is_some())
        {
            return Err(invalid_output("accessibilitySettingMutation.state"));
        }
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            previous,
            current,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<api::AccessibilityServiceRestartResponse> for AccessibilityServiceRestartResult {
    type Error = TrailClientError;

    fn try_from(source: api::AccessibilityServiceRestartResponse) -> Result<Self, Self::Error> {
        let generation = response_generation(
            &source.device_id,
            &source.session_id,
            source.generation,
            "accessibilityServiceRestart.response",
        )?;
        if source.elapsed_milliseconds < 0 {
            return Err(invalid_output("accessibilityServiceRestart.response"));
        }
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            recovered: source.recovered,
            elapsed_milliseconds: source.elapsed_milliseconds,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl From<AccessibilityTreeDetail> for api::AccessibilityTreeDetail {
    fn from(detail: AccessibilityTreeDetail) -> Self {
        match detail {
            AccessibilityTreeDetail::Standard => Self::Standard,
            AccessibilityTreeDetail::Full => Self::Full,
        }
    }
}

impl From<AccessibilityTreeLayer> for api::AccessibilityTreeLayer {
    fn from(layer: AccessibilityTreeLayer) -> Self {
        match layer {
            AccessibilityTreeLayer::Keyboard => Self::Keyboard,
            AccessibilityTreeLayer::Offscreen => Self::Offscreen,
            AccessibilityTreeLayer::System => Self::System,
        }
    }
}

impl AccessibilityTreeDetail {
    /// An application filter, when given, is a non-empty identifier.
    pub fn validate_application_filter(
        application_id: Option<&str>,
    ) -> Result<(), TrailClientError> {
        if application_id.is_some_and(|id| id.is_empty() || id.len() > 255) {
            return Err(TrailClientError::new(
                TrailClientErrorCode::InvalidArgument,
                "Accessibility tree application filter must be a non-empty identifier.",
            ));
        }
        Ok(())
    }
}

impl AccessibilitySettingState {
    /// A restore takes a snapshot of the device's settings: some, once each, in canonical order.
    pub fn validate_restore(settings: &[Self]) -> Result<(), TrailClientError> {
        let keys: Vec<_> = settings.iter().map(|state| state.key).collect();
        if keys.is_empty() || !AccessibilitySettingKey::is_canonical(&keys) {
            return Err(TrailClientError::new(
                TrailClientErrorCode::InvalidArgument,
                "Accessibility restore requires one full settings snapshot of the device.",
            ));
        }
        Ok(())
    }
}

impl AccessibilityTreeLayer {
    /// The `include` of a tree request: the chosen layers once each in canonical order, absent
    /// when none.
    pub fn wire_include(include: &[Self]) -> Option<Vec<api::AccessibilityTreeLayer>> {
        let layers: Vec<api::AccessibilityTreeLayer> = Self::ALL
            .iter()
            .filter(|layer| include.contains(layer))
            .map(|layer| (*layer).into())
            .collect();
        (!layers.is_empty()).then_some(layers)
    }
}

impl From<AccessibilitySettingsReadMode> for api::AccessibilitySettingsReadMode {
    fn from(mode: AccessibilitySettingsReadMode) -> Self {
        match mode {
            AccessibilitySettingsReadMode::Fast => Self::Fast,
            AccessibilitySettingsReadMode::Full => Self::Full,
        }
    }
}

impl From<AccessibilitySettingKey> for api::AccessibilitySettingKey {
    fn from(key: AccessibilitySettingKey) -> Self {
        use AccessibilitySettingKey as Key;
        match key {
            Key::Appearance => Self::Appearance,
            Key::TextSize => Self::TextSize,
            Key::DisplaySize => Self::DisplaySize,
            Key::BoldText => Self::BoldText,
            Key::IncreaseContrast => Self::IncreaseContrast,
            Key::ReduceMotion => Self::ReduceMotion,
            Key::ReduceTransparency => Self::ReduceTransparency,
            Key::ButtonShapes => Self::ButtonShapes,
            Key::InvertColors => Self::InvertColors,
            Key::ColorFilter => Self::ColorFilter,
        }
    }
}

impl From<&AccessibilitySettingState> for api::AccessibilitySettingState {
    fn from(state: &AccessibilitySettingState) -> Self {
        Self {
            key: state.key.into(),
            value: state.value.clone(),
            supported: state.supported,
            reason: state.reason.clone(),
        }
    }
}

#[cfg(test)]
mod tests {
    use serde_json::{Value, json};

    use super::*;

    fn tree(elements: Value, count: i64) -> Result<AccessibilityTreeResult, TrailClientError> {
        let response: api::AccessibilityTreeResponse = serde_json::from_value(json!({
            "deviceId": "android-emulator:Pixel", "sessionId": "s", "generation": 1,
            "schemaVersion": 1, "platform": "android", "applicationId": "com.example.app",
            "detail": "standard", "screen": {"width": 400, "height": 800},
            "observedTraits": ["checkable", "checked", "disabled", "secure"],
            "elementCount": count, "elements": elements,
            "metadata": {"protocolVersion": {"major": 0, "minor": 1}, "correlationId": "c"},
        }))
        .expect("tree response");
        response.try_into()
    }

    fn settings(
        mode: &str,
        catalog: Value,
        states: Value,
    ) -> Result<AccessibilitySettingsResult, TrailClientError> {
        let response: api::AccessibilitySettingsResponse = serde_json::from_value(json!({
            "deviceId": "android:Pixel_API_36", "sessionId": "s", "generation": 1, "mode": mode,
            "catalog": catalog, "settings": states,
            "metadata": {"protocolVersion": {"major": 0, "minor": 1}, "correlationId": "c"},
        }))
        .expect("settings response");
        response.try_into()
    }

    fn entry(key: &str, kind: &str, values: &[&str]) -> Value {
        json!({"key": key, "kind": kind, "acceptedValues": values})
    }

    fn state(key: &str, value: &str) -> Value {
        json!({"key": key, "value": value, "supported": true})
    }

    #[test]
    fn nested_elements_traits_and_reading_order_come_through() {
        let result = tree(
            json!([{"id": "e0", "role": "group", "readingOrder": 1, "children": [
                {"id": "e1", "role": "switch", "label": "Wi-Fi",
                 "traits": ["checkable", "checked"], "readingOrder": 2},
                {"id": "e2", "role": "text", "label": "12:30",
                 "applicationId": "com.android.systemui", "readingOrder": 3},
            ]}]),
            3,
        )
        .expect("valid tree");
        assert_eq!(result.platform, "android");
        assert_eq!(result.elements.len(), 1);
        let flat = result.flattened_elements();
        let ids: Vec<_> = flat.iter().map(|element| element.id.as_str()).collect();
        assert_eq!(ids, ["e0", "e1", "e2"]);
        assert_eq!(flat[1].traits, ["checkable", "checked"]);
        assert!(flat[0].traits.is_empty());
        assert_eq!(
            flat[2].application_id.as_deref(),
            Some("com.android.systemui")
        );
        let order: Vec<_> = flat.iter().map(|element| element.reading_order).collect();
        assert_eq!(order, [Some(1), Some(2), Some(3)]);
        assert_eq!(result.geometry, None);
        assert!(result.observed_traits.contains(&"checked".to_owned()));
    }

    #[test]
    fn an_element_count_that_does_not_match_the_elements_is_rejected() {
        let error = tree(json!([{"id": "e0", "role": "group"}]), 2).expect_err("count");
        assert_eq!(error, invalid_output("accessibilityTree.elementCount"));
    }

    #[test]
    fn encoding_leaves_out_empty_traits_and_children() {
        let mut element = AccessibilityTreeElement::new("e0", AccessibilityElementRole::Text);
        element.label = Some("Hi".to_owned());
        assert_eq!(
            serde_json::to_string(&element).expect("json"),
            r#"{"id":"e0","role":"text","label":"Hi"}"#
        );
    }

    #[test]
    fn an_android_catalog_without_ios_only_keys_decodes_with_its_raw_platform_steps() {
        let result = settings(
            "full",
            json!([
                entry("appearance", "choice", &["light", "dark"]),
                entry("text-size", "choice", &["0.85x", "1x", "1.6x", "2x"]),
                entry("display-size", "choice", &["356", "420", "460"]),
                entry("increase-contrast", "toggle", &["on", "off"]),
                entry("invert-colors", "toggle", &["on", "off"]),
            ]),
            json!([
                state("appearance", "dark"),
                state("text-size", "1.6x"),
                state("display-size", "420"),
                state("increase-contrast", "off"),
                state("invert-colors", "on"),
            ]),
        )
        .expect("android catalog");
        let keys: Vec<_> = result
            .catalog
            .iter()
            .map(|entry| entry.key.as_str())
            .collect();
        assert_eq!(
            keys,
            [
                "appearance",
                "text-size",
                "display-size",
                "increase-contrast",
                "invert-colors"
            ]
        );
        assert_eq!(result.settings[1].value.as_deref(), Some("1.6x"));
    }

    #[test]
    fn a_fast_read_reports_the_catalogs_fast_keys_only() {
        let result = settings(
            "fast",
            json!([
                entry("appearance", "choice", &["light", "dark"]),
                entry("text-size", "choice", &["L", "XL"]),
                entry("bold-text", "toggle", &["on", "off"]),
            ]),
            json!([state("appearance", "light"), state("text-size", "L")]),
        )
        .expect("fast read");
        let keys: Vec<_> = result.settings.iter().map(|state| state.key).collect();
        assert_eq!(
            keys,
            [
                AccessibilitySettingKey::Appearance,
                AccessibilitySettingKey::TextSize
            ]
        );
    }

    #[test]
    fn a_catalog_out_of_canonical_order_or_a_value_outside_its_steps_is_refused() {
        let out_of_order = settings(
            "full",
            json!([
                entry("invert-colors", "toggle", &["on", "off"]),
                entry("appearance", "choice", &["light", "dark"]),
            ]),
            json!([state("invert-colors", "on"), state("appearance", "dark")]),
        );
        assert_eq!(
            out_of_order,
            Err(invalid_output("accessibilitySettings.catalog"))
        );
        let off_step = settings(
            "full",
            json!([entry("text-size", "choice", &["L", "XL"])]),
            json!([state("text-size", "large")]),
        );
        assert_eq!(off_step, Err(invalid_output("accessibilitySettings.state")));
    }

    #[test]
    fn an_empty_filter_and_a_restore_without_a_canonical_snapshot_are_refused() {
        assert_eq!(
            AccessibilityTreeDetail::validate_application_filter(None),
            Ok(())
        );
        assert!(AccessibilityTreeDetail::validate_application_filter(Some("")).is_err());
        assert!(AccessibilitySettingState::validate_restore(&[]).is_err());
    }

    #[test]
    fn layers_are_requested_once_each_in_canonical_order() {
        use AccessibilityTreeLayer::{Keyboard, System};
        assert_eq!(AccessibilityTreeLayer::wire_include(&[]), None);
        assert_eq!(
            AccessibilityTreeLayer::wire_include(&[System, Keyboard, System]),
            Some(vec![
                api::AccessibilityTreeLayer::Keyboard,
                api::AccessibilityTreeLayer::System
            ])
        );
    }
}
