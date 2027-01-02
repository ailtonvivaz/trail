//! Element targeting over the accessibility tree this crate reads.
//!
//! The dependency points the other way: `trail-ios-input` owns input and declares what it reads
//! the surface through; the composition root hands it this.

use std::sync::Arc;

use async_trait::async_trait;
use trail_base::TrailResult;
use trail_ios_input::{
    IosAccessibilityFieldWriting, IosAccessibilitySurfaceReading, IosAccessibilityTree, IosAccessibilityTreeNode,
    IosPointOccupants, IosSimulatorFieldAtPoint, IosSimulatorFieldIdentity,
};
use trail_ios_shared::{IosAccessibilityCandidate, IosAccessibilitySurface, IosFieldEditor, IosFocusMiss};
use trail_runtime::{NormalizedPoint, ScreenGeometry, ScreenPoint};
use trail_tools::AccessibilityNode;

use crate::bridge::IosSimulatorAccessibilityBridge;
use crate::inspecting::{IosSimulatorAccessibilityInspecting, IosSimulatorAccessibilityTreeReport};

/// The screen point of a point normalized in the viewport.
pub(crate) fn screen_point(point: NormalizedPoint, geometry: &ScreenGeometry) -> TrailResult<ScreenPoint> {
    let viewport = geometry.viewport_in_screen_points;
    ScreenPoint::new(viewport.x + point.x * viewport.width, viewport.y + point.y * viewport.height)
}

#[derive(Clone)]
pub struct IosAccessibilitySurfaceAdapter {
    inspector: Arc<dyn IosSimulatorAccessibilityInspecting>,
}

impl Default for IosAccessibilitySurfaceAdapter {
    fn default() -> Self {
        Self::new(Arc::new(IosSimulatorAccessibilityBridge::new()))
    }
}

impl IosAccessibilitySurfaceAdapter {
    pub fn new(inspector: Arc<dyn IosSimulatorAccessibilityInspecting>) -> Self {
        Self { inspector }
    }

    pub(crate) fn tree(report: &IosSimulatorAccessibilityTreeReport, geometry: ScreenGeometry) -> IosAccessibilityTree {
        let nodes = report
            .nodes
            .iter()
            .zip(&report.process_ids)
            .map(|(node, &process_id)| IosAccessibilityTreeNode {
                index: node.index,
                parent_index: node.parent_index,
                candidate: Self::candidate(node),
                selected: node.selected,
                traits_raw: node.traits_raw,
                heading: node.heading,
                checkable: node.checkable,
                checked: node.checked,
                process_id,
                application_id: None,
            })
            .collect();
        let mut tree =
            IosAccessibilityTree::new(geometry, nodes, report.root_process_id, report.truncation_reason.clone());
        tree.external_control = report.external_control;
        tree
    }

    pub(crate) fn candidate(node: &AccessibilityNode) -> IosAccessibilityCandidate {
        IosAccessibilityCandidate {
            role: node.role.clone(),
            subrole: node.subrole.clone(),
            label: node.label.clone(),
            identifier: node.identifier.clone(),
            value: node.value.clone(),
            frame_in_screen_points: node.frame_in_screen_points,
            activation_point_in_screen_points: node.activation_point_in_screen_points,
            enabled: node.enabled,
            placeholder: node.placeholder.clone(),
            secure: node.secure,
            focused: node.focused,
        }
    }

    fn writer(&self) -> TrailResult<&dyn IosAccessibilityFieldWriting> {
        self.inspector.field_writer().ok_or_else(IosFieldEditor::unsupported)
    }
}

#[async_trait]
impl IosAccessibilitySurfaceReading for IosAccessibilitySurfaceAdapter {
    async fn surface(&self, device_id: &str, geometry: ScreenGeometry) -> TrailResult<IosAccessibilitySurface> {
        let nodes = self.inspector.capture_tree(device_id, geometry).await?;
        Ok(IosAccessibilitySurface { geometry, candidates: nodes.iter().map(Self::candidate).collect() })
    }

    /// Every perception read is the automation view, read whole: it costs a plain traversal
    /// ([`crate::IosAccessibilityTreeView`]).
    async fn perception_tree(&self, device_id: &str, geometry: ScreenGeometry) -> TrailResult<IosAccessibilityTree> {
        let report = self.inspector.capture_perception_tree_report(device_id, geometry).await?;
        Ok(Self::tree(&report, geometry))
    }

    async fn occupants_at_point(
        &self,
        device_id: &str,
        point: NormalizedPoint,
        geometry: ScreenGeometry,
    ) -> TrailResult<IosPointOccupants> {
        // The same tree the element was grounded in: a part the assistive tree folds into its
        // container (a Maps button over the map) would read as covered there.
        let hit = self.inspector.perception_hit_test(device_id, screen_point(point, &geometry)?, geometry).await?;
        Ok(IosPointOccupants {
            element: hit.element.as_ref().map(Self::candidate),
            touch_recipient: hit.touch_recipient.as_ref().map(Self::candidate),
        })
    }

    fn field_writer(&self) -> Option<&dyn IosAccessibilityFieldWriting> {
        Some(self)
    }
}

#[async_trait]
impl IosAccessibilityFieldWriting for IosAccessibilitySurfaceAdapter {
    async fn field_at_point(
        &self,
        device_id: &str,
        geometry: ScreenGeometry,
        point: NormalizedPoint,
        editor: &IosFieldEditor,
    ) -> TrailResult<IosSimulatorFieldAtPoint> {
        self.writer()?.field_at_point(device_id, geometry, point, editor).await
    }

    async fn focused_field_identity(
        &self,
        device_id: &str,
        geometry: ScreenGeometry,
        application_id: &str,
        editor: &IosFieldEditor,
    ) -> TrailResult<Result<IosSimulatorFieldIdentity, IosFocusMiss>> {
        self.writer()?.focused_field_identity(device_id, geometry, application_id, editor).await
    }
}
