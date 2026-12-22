//! Accessibility: the tree, hit tests, settings and service restarts.

use std::collections::HashSet;

use trail_api as api;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_tools::{
    AccessibilityElementRole, AccessibilityHitTestResult, AccessibilityNode,
    AccessibilityServiceRestartResult, AccessibilitySettingDescriptor, AccessibilitySettingKey,
    AccessibilitySettingKind, AccessibilitySettingMutationResult, AccessibilitySettingState,
    AccessibilitySettingsReadMode, AccessibilitySettingsResult, AccessibilityTreeDetail,
    AccessibilityTreeElement, AccessibilityTreeLayer, AccessibilityTreeOptions,
    AccessibilityTreeResult,
};

use crate::core::{exact_int, metadata, screen_geometry, screen_rect};

same_names!(fn detail(api::AccessibilityTreeDetail) -> AccessibilityTreeDetail { Standard, Full });
same_names!(fn detail_wire(AccessibilityTreeDetail) -> api::AccessibilityTreeDetail { Standard, Full });
same_names!(fn layer(api::AccessibilityTreeLayer) -> AccessibilityTreeLayer {
    Keyboard, Offscreen, System,
});
same_names!(fn layer_wire(AccessibilityTreeLayer) -> api::AccessibilityTreeLayer {
    Keyboard, Offscreen, System,
});
same_names!(fn role_wire(AccessibilityElementRole) -> api::AccessibilityElementRole {
    Application, Window, Group, Button, Link, Text, TextField, SearchField, Image, Switch,
    Checkbox, RadioButton, Slider, Picker, ProgressIndicator, List, Cell, Tab, TabBar,
    ScrollView, WebView, Keyboard, Key, Other,
});
same_names!(pub fn accessibility_settings_read_mode(api::AccessibilitySettingsReadMode) -> AccessibilitySettingsReadMode {
    Fast, Full,
});
same_names!(fn read_mode_wire(AccessibilitySettingsReadMode) -> api::AccessibilitySettingsReadMode {
    Fast, Full,
});
same_names!(pub fn accessibility_setting_key(api::AccessibilitySettingKey) -> AccessibilitySettingKey {
    Appearance, TextSize, DisplaySize, BoldText, IncreaseContrast, ReduceMotion,
    ReduceTransparency, ButtonShapes, InvertColors, ColorFilter,
});
same_names!(fn setting_key_wire(AccessibilitySettingKey) -> api::AccessibilitySettingKey {
    Appearance, TextSize, DisplaySize, BoldText, IncreaseContrast, ReduceMotion,
    ReduceTransparency, ButtonShapes, InvertColors, ColorFilter,
});
same_names!(fn setting_kind_wire(AccessibilitySettingKind) -> api::AccessibilitySettingKind {
    Toggle, Choice,
});

fn mismatch(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::ProtocolMismatch, message)
}

fn count(value: usize, field: &str) -> TrailResult<i64> {
    exact_int(value as u64, field)
}

pub fn accessibility_tree_options(
    source: &api::AccessibilityTreeRequest,
) -> TrailResult<AccessibilityTreeOptions> {
    let layers: HashSet<_> = source
        .include
        .iter()
        .flatten()
        .copied()
        .map(layer)
        .collect();
    AccessibilityTreeOptions::new(
        source.detail.map_or(AccessibilityTreeDetail::Standard, detail),
        source.application_id.clone(),
        layers,
    )
}

pub fn accessibility_tree(
    source: &AccessibilityTreeResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::AccessibilityTreeResponse> {
    let document = &source.document;
    let platform = match document.platform.as_str() {
        "ios" => api::AccessibilityPlatform::Ios,
        "android" => api::AccessibilityPlatform::Android,
        _ => return Err(mismatch("Accessibility tree platform or detail is invalid.")),
    };
    let truncation = document
        .truncation
        .as_deref()
        .map(|reason| {
            serde_json::from_value::<api::AccessibilityTreeTruncation>(reason.into())
                .map_err(|_| mismatch("Accessibility tree truncation is invalid."))
        })
        .transpose()?;
    Ok(api::AccessibilityTreeResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        schema_version: i64::from(document.schema_version),
        platform,
        application_id: document.application_id.clone(),
        detail: detail_wire(document.detail),
        screen: api::AccessibilityScreenSize {
            width: document.screen.width,
            height: document.screen.height,
        },
        observed_traits: document.observed_traits.clone(),
        element_count: count(document.element_count, "elementCount")?,
        collapsed_elements: document
            .collapsed_elements
            .map(|value| count(value, "collapsedElements"))
            .transpose()?,
        offscreen_elements: document
            .offscreen_elements
            .map(|value| count(value, "offscreenElements"))
            .transpose()?,
        keyboard_elements: document
            .keyboard_elements
            .map(|value| count(value, "keyboardElements"))
            .transpose()?,
        system_elements: document
            .system_elements
            .map(|value| count(value, "systemElements"))
            .transpose()?,
        layers: document
            .layers
            .as_ref()
            .map(|layers| layers.iter().copied().map(layer_wire).collect()),
        filter: document
            .filter
            .as_ref()
            .map(|filter| {
                TrailResult::Ok(api::AccessibilityTreeFilter {
                    application_id: filter.application_id.clone(),
                    excluded_elements: count(filter.excluded_elements, "excludedElements")?,
                })
            })
            .transpose()?,
        truncation,
        geometry: document.geometry.as_ref().map(screen_geometry),
        elements: document
            .elements
            .iter()
            .map(tree_element)
            .collect::<TrailResult<_>>()?,
        metadata: metadata(correlation_id, version),
    })
}

fn tree_element(source: &AccessibilityTreeElement) -> TrailResult<api::AccessibilityTreeElement> {
    let offscreen = source.offscreen.as_deref().and_then(|value| {
        serde_json::from_value::<api::AccessibilityTreeElementOffscreen>(value.into()).ok()
    });
    Ok(api::AccessibilityTreeElement {
        id: source.id.clone(),
        role: role_wire(source.role),
        label: source.label.clone(),
        value: source.value.clone(),
        hint: source.hint.clone(),
        placeholder: source.placeholder.clone(),
        role_description: source.role_description.clone(),
        identifier: source.identifier.clone(),
        frame: source.frame.as_ref().map(|frame| api::AccessibilityNormalizedFrame {
            x: frame.x,
            y: frame.y,
            width: frame.width,
            height: frame.height,
        }),
        traits: (!source.traits.is_empty()).then(|| source.traits.clone()),
        reading_order: source
            .reading_order
            .map(|value| count(value, "readingOrder"))
            .transpose()?,
        application_id: source.application_id.clone(),
        covered_by: source.covered_by.clone(),
        offscreen,
        native_role: source.native_role.clone(),
        children: (!source.children.is_empty())
            .then(|| {
                source
                    .children
                    .iter()
                    .map(tree_element)
                    .collect::<TrailResult<_>>()
            })
            .transpose()?,
    })
}

pub fn accessibility_hit_test(
    source: &AccessibilityHitTestResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::AccessibilityHitTestResponse> {
    Ok(api::AccessibilityHitTestResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        point: api::NormalizedPoint {
            x: source.point.x,
            y: source.point.y,
        },
        geometry: screen_geometry(&source.geometry),
        node: source.node.as_ref().map(node).transpose()?,
        metadata: metadata(correlation_id, version),
    })
}

fn node(source: &AccessibilityNode) -> TrailResult<api::AccessibilityNode> {
    Ok(api::AccessibilityNode {
        index: count(source.index, "index")?,
        parent_index: source
            .parent_index
            .map(|value| count(value, "parentIndex"))
            .transpose()?,
        depth: count(source.depth, "depth")?,
        role: source.role.clone(),
        subrole: source.subrole.clone(),
        label: source.label.clone(),
        identifier: source.identifier.clone(),
        value: source.value.clone(),
        help: source.help.clone(),
        placeholder: source.placeholder.clone(),
        role_description: source.role_description.clone(),
        frame_in_screen_points: source.frame_in_screen_points.map(screen_rect),
        activation_point_in_screen_points: source
            .activation_point_in_screen_points
            .map(|point| api::ScreenPoint {
                x: point.x,
                y: point.y,
            }),
        enabled: source.enabled,
        focused: source.focused,
        selected: source.selected,
        traits_raw: source
            .traits_raw
            .map(|value| exact_int(value, "traitsRaw"))
            .transpose()?,
        secure: source.secure,
        heading: source.heading,
        checkable: source.checkable,
        checked: source.checked,
    })
}

pub fn accessibility_setting_state(
    source: &api::AccessibilitySettingState,
) -> TrailResult<AccessibilitySettingState> {
    AccessibilitySettingState::new(
        accessibility_setting_key(source.key),
        source.value.clone(),
        source.supported,
        source.reason.clone(),
    )
}

pub fn accessibility_settings(
    source: &AccessibilitySettingsResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::AccessibilitySettingsResponse> {
    Ok(api::AccessibilitySettingsResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        mode: read_mode_wire(source.mode),
        catalog: source.catalog.iter().map(setting_descriptor).collect(),
        settings: source.settings.iter().map(setting_state_wire).collect(),
        metadata: metadata(correlation_id, version),
    })
}

pub fn accessibility_setting_mutation(
    source: &AccessibilitySettingMutationResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::AccessibilitySettingMutationResponse> {
    Ok(api::AccessibilitySettingMutationResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        previous: setting_state_wire(&source.previous),
        current: setting_state_wire(&source.current),
        metadata: metadata(correlation_id, version),
    })
}

pub fn accessibility_service_restart(
    source: &AccessibilityServiceRestartResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::AccessibilityServiceRestartResponse> {
    Ok(api::AccessibilityServiceRestartResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        recovered: source.recovered,
        elapsed_milliseconds: source.elapsed_milliseconds,
        metadata: metadata(correlation_id, version),
    })
}

fn setting_descriptor(
    source: &AccessibilitySettingDescriptor,
) -> api::AccessibilitySettingDescriptor {
    api::AccessibilitySettingDescriptor {
        key: setting_key_wire(source.key),
        kind: setting_kind_wire(source.kind),
        accepted_values: source.accepted_values.clone(),
        note: source.note.clone(),
    }
}

fn setting_state_wire(source: &AccessibilitySettingState) -> api::AccessibilitySettingState {
    api::AccessibilitySettingState {
        key: setting_key_wire(source.key),
        value: source.value.clone(),
        supported: source.supported,
        reason: source.reason.clone(),
    }
}
