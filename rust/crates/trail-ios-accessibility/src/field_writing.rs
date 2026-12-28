//! Which guest object a text field is, for typing into that field and no other.

use async_trait::async_trait;
use trail_base::TrailResult;
use trail_ios_input::{
    IosAccessibilityFieldWriting, IosAccessibilityFocus, IosSimulatorFieldAtPoint, IosSimulatorFieldIdentity,
};
use trail_ios_shared::{IosFieldEditor, IosFocusMiss};
use trail_runtime::{NormalizedPoint, ScreenGeometry};

use crate::bridge::{Element, IosSimulatorAccessibilityBridge, PERCEPTION_VIEW};
use crate::elements::CapturedElement;
use crate::native::BridgedElements;
use crate::surface_adapter::{IosAccessibilitySurfaceAdapter, screen_point};
use crate::text::same;

#[async_trait]
impl IosAccessibilityFieldWriting for IosSimulatorAccessibilityBridge {
    async fn field_at_point(
        &self,
        device_id: &str,
        geometry: ScreenGeometry,
        point: NormalizedPoint,
        editor: &IosFieldEditor,
    ) -> TrailResult<IosSimulatorFieldAtPoint> {
        let elsewhere = || IosFieldEditor::unidentified_because(Some(IosFocusMiss::PointOnAnotherElement));
        let location = screen_point(point, &geometry)?;
        let editor = editor.clone();
        let results = self
            .hit_test_view(device_id, &[location], geometry, *PERCEPTION_VIEW, move |captured| {
                let candidate = IosAccessibilitySurfaceAdapter::candidate(&captured.node(0, None, 0)?);
                if !editor.matches(&candidate, captured.traits_raw) {
                    return Err(elsewhere());
                }
                let unfocused =
                    !IosAccessibilityFocus::is_editing(captured.traits_raw) && captured.focused != Some(true);
                Ok(field_identity_of(captured).map(|identity| IosSimulatorFieldAtPoint { identity, unfocused }))
            })
            .await?;
        results.into_iter().next().flatten().and_then(|(_, field)| field).ok_or_else(elsewhere)
    }

    async fn focused_field_identity(
        &self,
        device_id: &str,
        geometry: ScreenGeometry,
        application_id: &str,
        editor: &IosFieldEditor,
    ) -> TrailResult<Result<IosSimulatorFieldIdentity, IosFocusMiss>> {
        let (editor, application_id) = (editor.clone(), application_id.to_owned());
        self.with_tree(device_id, geometry, *PERCEPTION_VIEW, move |report, captures| {
            let tree = IosAccessibilitySurfaceAdapter::tree(&report, geometry).attributed();
            let receiver = match IosAccessibilityFocus::focus_receiver(&tree, &editor, &application_id) {
                Ok(receiver) => receiver,
                Err(miss) => return Ok(Err(miss)),
            };
            let mut matches = captures.elements.values().filter(|element| {
                element.identifier.as_deref().is_some_and(|identifier| same(identifier, &editor.identifier))
            });
            let (Some(field), None) = (matches.next(), matches.next()) else {
                return Ok(Err(IosFocusMiss::IdentifierNotUnique));
            };
            if field.process_id != receiver.process_id {
                return Ok(Err(IosFocusMiss::OtherProcess));
            }
            Ok(field_identity_of(field).ok_or(IosFocusMiss::ObjectChanged))
        })
        .await
    }
}

/// The guest object of a captured element, when the translation names it.
fn field_identity_of(captured: &CapturedElement<Element>) -> Option<IosSimulatorFieldIdentity> {
    captured.process_id?;
    let (process_id, object_id) = BridgedElements::object_identity(&captured.element)?;
    Some(IosSimulatorFieldIdentity { process_id, object_id })
}
