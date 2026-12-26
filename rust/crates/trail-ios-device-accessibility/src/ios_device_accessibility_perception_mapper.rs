//! Turns one walk of the remote accessibility service into the platform observation the Runtime
//! builds a perception snapshot from. Pure. Frames stay in the UI's own space, like the
//! simulator's; the conversion to the HID panel is `IosDeviceAxCoordinates`, applied by the element
//! tap.

use std::collections::HashSet;

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_shared::{IosAccessibilityRoles, IosAccessibilityTextFocus, IosAutomationElementType};
use trail_runtime::{
    ElementAccessibilityHint, PerceptionRole, PlatformPerceptionNode, PlatformPerceptionObservation, ScreenGeometry,
    ScreenRect, perception_limits,
};
use unicode_segmentation::UnicodeSegmentation;

use crate::ios_device_accessibility_reader::{IosDeviceAxFrame, IosDeviceAxNode, IosDeviceAxWalk};

pub struct IosDeviceAccessibilityPerceptionMapper;

impl IosDeviceAccessibilityPerceptionMapper {
    /// `UIAccessibilityTraitHeader`.
    pub const HEADER_TRAIT_BIT: u64 = 1 << 16;
    /// The secure-text trait of the remote service: the value of such a field is never read out.
    pub const SECURE_TRAIT_BIT: u64 = IosAccessibilityRoles::SECURE_TEXT_FIELD_TRAIT_BIT;
    /// The remote service's `scrollable` trait (bit 33): set on the elements inside a scrolling
    /// area, not on the area. The service sends no scroll-view node for a list (measured on the
    /// Settings app, iOS 27.3: a flat list under the app's group), so the area is the parent the
    /// trait starts under.
    pub const SCROLLABLE_TRAIT_BIT: u64 = 1 << 33;

    pub fn observation(
        walk: &IosDeviceAxWalk,
        application_id: &str,
        geometry: ScreenGeometry,
        system_owner: Option<&str>,
    ) -> TrailResult<PlatformPerceptionObservation> {
        if walk.nodes.first().is_none_or(|root| root.parent_index.is_some()) {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The iPhone's accessibility tree has no root element.",
            )
            .retryable(true));
        }
        let mut text_clipped = false;
        let mut keyboard_visible = false;
        let scroll_areas = Self::scroll_areas(&walk.nodes);
        let mut nodes = Vec::with_capacity(walk.nodes.len());
        for (offset, node) in walk.nodes.iter().enumerate() {
            let mut role = Self::role(node);
            if offset == 0 && system_owner.is_some_and(|owner| !owner.is_empty()) {
                role = PerceptionRole::Window;
            }
            if matches!(role, PerceptionRole::Key | PerceptionRole::Keyboard) {
                keyboard_visible = true;
            }
            let secure = role == PerceptionRole::SecureTextField || node.traits & Self::SECURE_TRAIT_BIT != 0;
            let is_text_entry = matches!(
                role,
                PerceptionRole::TextField
                    | PerceptionRole::SecureTextField
                    | PerceptionRole::TextArea
                    | PerceptionRole::SearchField
            );
            let value = if node.value.is_empty() { &node.value_description } else { &node.value };
            let mut frame = rect(node.frame)?;
            if offset == 0 && role == PerceptionRole::Window && frame.is_empty() {
                frame = geometry.viewport_in_screen_points;
            }
            let mut mapped = PlatformPerceptionNode::new(
                offset,
                node.parent_index,
                role,
                format!("automation:{}/role:{}", node.automation_type, node.role),
                frame,
                node.is_enabled,
            );
            mapped.accessibility_identifier = clip(&node.identifier, &mut text_clipped);
            mapped.label = clip(&node.label, &mut text_clipped);
            mapped.value = if secure { None } else { clip(value, &mut text_clipped) };
            mapped.placeholder = clip(&node.placeholder, &mut text_clipped);
            // Keyboard focus is only known to mean something on a text field.
            mapped.focused =
                is_text_entry.then(|| node.is_focused || IosAccessibilityTextFocus::is_editing(Some(node.traits)));
            mapped.selected = Some(node.is_selected);
            mapped.heading = (node.traits & Self::HEADER_TRAIT_BIT != 0).then_some(true);
            mapped.system_owner =
                if offset == 0 && role == PerceptionRole::Window { system_owner.map(str::to_owned) } else { None };
            mapped.scrollable = (is_scroll_container(node) || scroll_areas.contains(&offset)).then_some(true);
            mapped.activation_point_in_screen_points = node.activation_point_in_screen_points();
            mapped.accessibility_hint = (role == PerceptionRole::Button
                && !node.help.is_empty()
                && node.help.len() <= perception_limits::MAXIMUM_TEXT_BYTES)
                .then(|| ElementAccessibilityHint { text: node.help.clone(), process_id: node.object.pid });
            nodes.push(mapped.normalized());
        }
        let mut reasons = Vec::new();
        if let Some(truncation) = walk.truncation {
            reasons.push(truncation.as_str());
        }
        if text_clipped {
            reasons.push("text_limit");
        }
        let mut observation = PlatformPerceptionObservation::new(application_id, geometry, nodes);
        observation.truncated = !reasons.is_empty();
        observation.truncation_reason = (!reasons.is_empty()).then(|| reasons.join(","));
        observation.keyboard_visible = Some(keyboard_visible);
        Ok(observation)
    }

    /// Canonical role: the public `XCUIElementType` first, then the trait overrides both platforms
    /// share.
    pub fn role(node: &IosDeviceAxNode) -> PerceptionRole {
        let element_type = IosAutomationElementType::from_raw_value(node.automation_type);
        IosAccessibilityRoles::applying_traits(
            element_type.map_or(PerceptionRole::Other, IosAutomationElementType::canonical_role),
            element_type == Some(IosAutomationElementType::SecureTextField),
            element_type == Some(IosAutomationElementType::Other),
            Some(node.traits),
        )
    }

    /// The parents a `scrollable`-trait run starts under: each element with the trait whose parent
    /// lacks it marks that parent as the scrolling area.
    pub fn scroll_areas(nodes: &[IosDeviceAxNode]) -> HashSet<usize> {
        nodes
            .iter()
            .filter(|node| node.traits & Self::SCROLLABLE_TRAIT_BIT != 0)
            .filter_map(|node| node.parent_index)
            .filter(|parent| nodes.get(*parent).is_some_and(|node| node.traits & Self::SCROLLABLE_TRAIT_BIT == 0))
            .collect()
    }
}

fn is_scroll_container(node: &IosDeviceAxNode) -> bool {
    use IosAutomationElementType as Type;
    matches!(
        Type::from_raw_value(node.automation_type),
        Some(Type::ScrollView | Type::Table | Type::CollectionView | Type::WebView)
    )
}

fn rect(frame: Option<IosDeviceAxFrame>) -> TrailResult<ScreenRect> {
    match frame {
        Some(frame) if [frame.x, frame.y, frame.width, frame.height].iter().all(|value| value.is_finite()) => {
            ScreenRect::new(frame.x, frame.y, frame.width.max(0.0), frame.height.max(0.0))
        }
        _ => ScreenRect::new(0.0, 0.0, 0.0, 0.0),
    }
}

/// Bounds a field to Perception's per-field limit, keeping whole characters.
fn clip(text: &str, clipped: &mut bool) -> Option<String> {
    if text.is_empty() {
        return None;
    }
    let limit = perception_limits::MAXIMUM_TEXT_BYTES;
    if text.len() <= limit {
        return Some(text.to_owned());
    }
    *clipped = true;
    let mut end = 0;
    for (start, character) in text.grapheme_indices(true) {
        if start + character.len() > limit {
            break;
        }
        end = start + character.len();
    }
    Some(text[..end].to_owned())
}
