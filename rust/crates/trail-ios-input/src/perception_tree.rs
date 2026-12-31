//! One read of the host accessibility tree, as Perception needs it.

use trail_ios_shared::IosAccessibilityCandidate;
use trail_runtime::ScreenGeometry;

use crate::process_identity::IosSimulatorProcessIdentity;

/// One node of the host accessibility tree, in preorder.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct IosAccessibilityTreeNode {
    pub index: usize,
    pub parent_index: Option<usize>,
    pub candidate: IosAccessibilityCandidate,
    pub selected: Option<bool>,
    pub traits_raw: Option<u64>,
    pub heading: Option<bool>,
    pub checkable: Option<bool>,
    pub checked: Option<bool>,
    /// The guest process the element belongs to; `None` when the translation did not say.
    pub process_id: Option<i32>,
    /// The application that process runs; `None` when it runs none (a WebKit WebContent service the
    /// app owns) or the host could not tell. Filled by `IosAccessibilityTree::attributed`.
    pub application_id: Option<String>,
}

/// One read of the host accessibility tree of the frontmost application.
#[derive(Debug, Clone, PartialEq)]
pub struct IosAccessibilityTree {
    pub geometry: ScreenGeometry,
    pub nodes: Vec<IosAccessibilityTreeNode>,
    pub root_process_id: Option<i32>,
    /// Why the reader stopped early (`node_limit`, `depth_limit`, `probe_limit`); `None` if it did
    /// not.
    pub truncation_reason: Option<String>,
    /// A foreign control answered a hit-test in the area of the empty app tree.
    pub external_control: bool,
    /// The bundle identifier of the frontmost application, when the host could tell.
    pub root_bundle_identifier: Option<String>,
    /// Whether that application is a system view service, which draws inside another app.
    pub root_is_view_service: bool,
}

impl IosAccessibilityTree {
    pub fn new(
        geometry: ScreenGeometry,
        nodes: Vec<IosAccessibilityTreeNode>,
        root_process_id: Option<i32>,
        truncation_reason: Option<String>,
    ) -> Self {
        Self {
            geometry,
            nodes,
            root_process_id,
            truncation_reason,
            external_control: false,
            root_bundle_identifier: None,
            root_is_view_service: false,
        }
    }

    /// Names the application each node's process runs, and the root's, with one resolution per
    /// process. The same attribution `trail accessibility tree` gives each node its owner with, so
    /// both read the same app. It reads the host's files.
    pub fn attributed(self) -> Self {
        self.attributed_with(
            IosSimulatorProcessIdentity::bundle_identifier,
            IosSimulatorProcessIdentity::is_view_service,
        )
    }

    pub fn attributed_with(
        mut self,
        resolve: impl Fn(i32) -> Option<String>,
        is_view_service: impl Fn(i32) -> bool,
    ) -> Self {
        let processes: Vec<Option<i32>> =
            std::iter::once(self.root_process_id).chain(self.nodes.iter().map(|node| node.process_id)).collect();
        let mut owners = IosSimulatorProcessIdentity::application_ids(&processes, resolve).into_iter();
        self.root_bundle_identifier = owners.next().flatten();
        for (node, owner) in self.nodes.iter_mut().zip(owners) {
            node.application_id = owner;
        }
        self.root_is_view_service = self.root_process_id.is_some_and(is_view_service);
        self
    }
}
