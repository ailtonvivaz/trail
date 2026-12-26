//! Reading the accessibility surface of one booted Simulator. The reader is implemented over
//! AXPTranslator elsewhere and injected, so this crate stays free of it. The pure targeting rules
//! for a grounded element live in `trail-ios-shared`, shared with the physical iPhone.

use async_trait::async_trait;
use trail_base::TrailResult;
use trail_ios_shared::{IosAccessibilityCandidate, IosAccessibilitySurface, IosFieldEditor, IosFocusMiss};
use trail_runtime::{NormalizedPoint, ScreenGeometry};

use crate::perception_tree::IosAccessibilityTree;

#[async_trait]
pub trait IosAccessibilitySurfaceReading: Send + Sync {
    /// Geometry is passed in rather than read here: the Session already owns the authority on which
    /// panel is lit and how it is rotated, and a second reader would be a second truth.
    async fn surface(&self, device_id: &str, geometry: ScreenGeometry) -> TrailResult<IosAccessibilitySurface>;

    /// The same read, as a tree with its process and truncation evidence: Perception's source.
    async fn perception_tree(&self, device_id: &str, geometry: ScreenGeometry) -> TrailResult<IosAccessibilityTree>;

    /// What is actually on top at this point. The accessibility tree has no `isHittable`, so this is
    /// the only way to learn that something covers the element.
    async fn element_at_point(
        &self,
        device_id: &str,
        point: NormalizedPoint,
        geometry: ScreenGeometry,
    ) -> TrailResult<Option<IosAccessibilityCandidate>>;

    /// The writer of the same source, when it can identify fields.
    fn field_writer(&self) -> Option<&dyn IosAccessibilityFieldWriting> {
        None
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct IosSimulatorFieldIdentity {
    pub process_id: i32,
    pub object_id: u64,
}

#[async_trait]
pub trait IosAccessibilityFieldWriting: Send + Sync {
    async fn field_identity(
        &self,
        device_id: &str,
        geometry: ScreenGeometry,
        point: NormalizedPoint,
        editor: &IosFieldEditor,
    ) -> TrailResult<IosSimulatorFieldIdentity>;

    /// The identity of the object holding keyboard focus when it is the field `editor` names;
    /// otherwise why it is not proven (focus elsewhere or yet to arrive).
    async fn focused_field_identity(
        &self,
        device_id: &str,
        geometry: ScreenGeometry,
        application_id: &str,
        editor: &IosFieldEditor,
    ) -> TrailResult<Result<IosSimulatorFieldIdentity, IosFocusMiss>>;
}
