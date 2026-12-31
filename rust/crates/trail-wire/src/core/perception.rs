//! Perception snapshots, elements and the screen reader state they carry.

use trail_api as api;
use trail_base::TrailResult;
use trail_runtime::{
    AgentPerceptionProjector, PerceptionClippedField, PerceptionElement, PerceptionOffscreenHint,
    PerceptionOffscreenSide, PerceptionProjection, PerceptionQuality, PerceptionReadiness, PerceptionRole,
    PerceptionSnapshot, ScreenReaderExpectation, ScreenReaderKind, ScreenReaderState, ScreenReaderVariant,
};

use crate::core::applications::application_presence;
use crate::core::mapping::{clamped, exact_int, same_variants};
use crate::core::metadata::metadata;
use crate::core::screen::{screen_geometry, screen_rect};

same_variants!(pub(crate) fn perception_projection(PerceptionProjection) -> api::PerceptionProjection {
    Canonical, Agent,
});

same_variants!(fn perception_quality(PerceptionQuality) -> api::PerceptionQuality {
    Complete, Truncated,
});

same_variants!(fn perception_readiness(PerceptionReadiness) -> api::PerceptionReadiness {
    Ready, Loading, Blank, Transitioning,
});

same_variants!(pub(crate) fn perception_role(PerceptionRole) -> api::PerceptionRole {
    Application, Window, Button, Text, TextField, SecureTextField, TextArea, Switch, Slider, Link,
    Image, List, ListItem, ScrollView, NavigationBar, TabBar, Tab, SearchField, Picker,
    ProgressIndicator, Keyboard, Key, Menu, MenuItem, Other,
});

same_variants!(pub(crate) fn runtime_perception_role(api::PerceptionRole) -> PerceptionRole {
    Application, Window, Button, Text, TextField, SecureTextField, TextArea, Switch, Slider, Link,
    Image, List, ListItem, ScrollView, NavigationBar, TabBar, Tab, SearchField, Picker,
    ProgressIndicator, Keyboard, Key, Menu, MenuItem, Other,
});

same_variants!(fn clipped_field(PerceptionClippedField) -> api::PerceptionClippedField {
    PlatformRole, Label, Title, Value, Placeholder,
});

same_variants!(fn element_offscreen(PerceptionOffscreenSide) -> api::PerceptionElementOffscreen {
    Above, Below, Left, Right,
});

same_variants!(fn hint_side(PerceptionOffscreenSide) -> api::PerceptionOffscreenHintSide {
    Above, Below, Left, Right,
});

same_variants!(pub(crate) fn screen_reader_expectation(api::ScreenReaderExpectation) -> ScreenReaderExpectation {
    On, Off,
});

same_variants!(fn reader_kind(ScreenReaderKind) -> api::ScreenReaderKind { VoiceOver, TalkBack });

same_variants!(fn reader_variant(ScreenReaderVariant) -> api::ScreenReaderVariant {
    Google, Samsung,
});

pub fn screen_reader_state(source: &ScreenReaderState) -> api::ScreenReaderState {
    api::ScreenReaderState {
        enabled: source.enabled,
        reader: reader_kind(source.reader),
        variant: source.variant.map(reader_variant),
        installed_variants: source
            .installed_variants
            .as_ref()
            .map(|variants| variants.iter().copied().map(reader_variant).collect()),
        touch_reaches_reader: source.touch_reaches_reader,
    }
}

/// Only directed snapshot replies negotiate this diagnostic. Observations share one
/// payload across clients, including versions that reject unknown fields.
pub fn explicit_perception_snapshot(
    source: &PerceptionSnapshot,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::PerceptionSnapshotResponse> {
    let mut response = perception_snapshot(source, correlation_id, version)?;
    if source.external_control && version >= (api::ProtocolVersion { major: 0, minor: 11 }) {
        response.external_control_hint = Some(
            "Trail detected a button from another process in the app area. This snapshot cannot show it. \
             Use take_screenshot or trail screen image screen.png, then tap by point."
                .to_owned(),
        );
    }
    Ok(response)
}

pub fn perception_snapshot(
    source: &PerceptionSnapshot,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::PerceptionSnapshotResponse> {
    let agent = source.projection == PerceptionProjection::Agent;
    Ok(api::PerceptionSnapshotResponse {
        snapshot_id: source.snapshot_id.clone(),
        projection: perception_projection(source.projection),
        device_id: source.device_id.as_str().to_owned(),
        application_id: source.application_id.clone(),
        geometry: screen_geometry(&source.geometry),
        quality: perception_quality(source.quality),
        external_control_hint: None,
        truncated: source.truncated,
        truncation_reason: source.truncation_reason.clone(),
        omitted_element_count: Some(clamped(source.omitted_element_count)),
        readiness: Some(perception_readiness(source.readiness)),
        keyboard_visible: source.keyboard_visible,
        elements: source.elements.iter().map(|element| perception_element(element, agent)).collect(),
        offscreen: source.offscreen.as_ref().map(|hints| hints.iter().map(offscreen_hint).collect()),
        presence: source.presence.map(application_presence),
        screen_reader: source.screen_reader.as_ref().map(screen_reader_state),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        mutation_sequence: exact_int(source.mutation_sequence, "mutationSequence")?,
        captured_at_monotonic_nanoseconds: exact_int(
            source.captured_at_monotonic_nanoseconds,
            "capturedAtMonotonicNanoseconds",
        )?,
        semantic_fingerprint: source.semantic_fingerprint.clone(),
        metadata: metadata(correlation_id, version),
    })
}

fn offscreen_hint(source: &PerceptionOffscreenHint) -> api::PerceptionOffscreenHint {
    api::PerceptionOffscreenHint {
        side: hint_side(source.side),
        count: clamped(source.count),
        labels: source.labels.clone(),
    }
}

/// The agent projection travels lean: a 16-hex identity and no `index`/`depth` (flat, renumbered:
/// `elementId` says the position). The budget it was cut to counts exactly this form
/// (`AgentPerceptionProjector`).
fn perception_element(source: &PerceptionElement, agent: bool) -> api::PerceptionElement {
    api::PerceptionElement {
        element_id: source.element_id.clone(),
        stable_id: if agent {
            AgentPerceptionProjector::agent_stable_id(&source.stable_id)
        } else {
            source.stable_id.clone()
        },
        parent_element_id: source.parent_element_id.clone(),
        index: (!agent).then(|| clamped(source.index)),
        depth: (!agent).then(|| clamped(source.depth)),
        role: perception_role(source.role),
        platform_role: source.platform_role.clone(),
        accessibility_identifier: source.accessibility_identifier.clone(),
        label: source.label.clone(),
        title: source.title.clone(),
        value: source.value.clone(),
        placeholder: source.placeholder.clone(),
        frame_in_screen_points: screen_rect(source.frame_in_screen_points),
        enabled: source.enabled,
        focused: source.focused,
        selected: source.selected,
        heading: source.heading,
        checkable: source.checkable,
        checked: source.checked,
        system_owner: source.system_owner.clone(),
        scrollable: source.scrollable,
        can_scroll_forward: source.can_scroll_forward,
        can_scroll_backward: source.can_scroll_backward,
        clipped_fields: source
            .clipped_fields
            .as_ref()
            .map(|fields| fields.iter().copied().map(clipped_field).collect()),
        offscreen: source.offscreen.map(element_offscreen),
        covered_by: source.covered_by.clone(),
    }
}
