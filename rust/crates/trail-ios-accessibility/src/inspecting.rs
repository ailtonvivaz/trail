//! What a reader of the Simulator's accessibility tree offers.

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_input::IosAccessibilityFieldWriting;
use trail_runtime::{ScreenGeometry, ScreenPoint};
use trail_tools::AccessibilityNode;

/// One read of the accessibility tree with what a plain node list cannot say: which guest
/// process each node belongs to, and whether a limit cut the read.
#[derive(Debug, Clone, PartialEq)]
pub struct IosSimulatorAccessibilityTreeReport {
    pub nodes: Vec<AccessibilityNode>,
    /// Parallel to `nodes`; `None` when the translation did not say.
    pub process_ids: Vec<Option<i32>>,
    /// The frontmost application's process: the root's.
    pub root_process_id: Option<i32>,
    /// A hit-test found a button of another process missing from the empty app tree.
    pub external_control: bool,
    /// Why a traversal limit cut the read, if any.
    pub truncation_reason: Option<String>,
}

/// What a point holds for an element about to be tapped there.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct PerceptionHit {
    /// The element accessibility has at the point, looking through what is not one.
    pub element: Option<AccessibilityNode>,
    /// What the app's own touch routing finds there; `None` when the guest did not say.
    pub touch_recipient: Option<AccessibilityNode>,
}

#[async_trait]
pub trait IosSimulatorAccessibilityInspecting: Send + Sync {
    async fn capture_tree(&self, device_udid: &str, geometry: ScreenGeometry) -> TrailResult<Vec<AccessibilityNode>>;

    /// Identifying fields for directed typing, when this reader can.
    fn field_writer(&self) -> Option<&dyn IosAccessibilityFieldWriting> {
        None
    }

    /// For an inspector that only lists nodes: no process and no truncation evidence.
    async fn capture_tree_report(
        &self,
        device_udid: &str,
        geometry: ScreenGeometry,
    ) -> TrailResult<IosSimulatorAccessibilityTreeReport> {
        let nodes = self.capture_tree(device_udid, geometry).await?;
        let process_ids = vec![None; nodes.len()];
        Ok(IosSimulatorAccessibilityTreeReport {
            nodes,
            process_ids,
            root_process_id: None,
            truncation_reason: None,
            external_control: false,
        })
    }

    /// The tree the Perception reads: the automation view
    /// ([`crate::IosAccessibilityTreeView`]), every element a person can touch, by plain
    /// traversal. For an inspector with one tree: that one.
    async fn capture_perception_tree_report(
        &self,
        device_udid: &str,
        geometry: ScreenGeometry,
    ) -> TrailResult<IosSimulatorAccessibilityTreeReport> {
        self.capture_tree_report(device_udid, geometry).await
    }

    async fn hit_test(
        &self,
        device_udid: &str,
        point_in_screen_points: ScreenPoint,
        geometry: ScreenGeometry,
    ) -> TrailResult<Option<AccessibilityNode>> {
        let mut results = self.hit_test_batch(device_udid, &[point_in_screen_points], geometry).await?;
        match (results.len(), results.pop()) {
            (1, Some(node)) => Ok(node),
            _ => Err(TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "The iOS Simulator accessibility hit-test batch changed result cardinality.",
            )),
        }
    }

    async fn hit_test_batch(
        &self,
        device_udid: &str,
        points_in_screen_points: &[ScreenPoint],
        geometry: ScreenGeometry,
    ) -> TrailResult<Vec<Option<AccessibilityNode>>>;

    /// The element at a point as the Perception's tree has it
    /// ([`Self::capture_perception_tree_report`]): what an element grounded in that tree is
    /// checked against before a tap, with what takes a touch there. For an inspector with one tree:
    /// that one, and no word about the touch.
    async fn perception_hit_test(
        &self,
        device_udid: &str,
        point_in_screen_points: ScreenPoint,
        geometry: ScreenGeometry,
    ) -> TrailResult<PerceptionHit> {
        let element = self.hit_test(device_udid, point_in_screen_points, geometry).await?;
        Ok(PerceptionHit { element, touch_recipient: None })
    }
}
