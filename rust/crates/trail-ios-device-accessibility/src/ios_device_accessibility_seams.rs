//! What the accessibility tools borrow from the Session's connection: the tree and hit test of the
//! device's remote accessibility service, and the restart of its accessibility daemon. Narrow
//! traits, never kept, so the provider is tested with a fake connection.

use async_trait::async_trait;
use trail_base::TrailResult;
use trail_runtime::{NormalizedPoint, ScreenGeometry, ScreenPoint, ScreenRect};

use crate::IosDeviceAccessibilityRestartResult;

/// One element of a physical iPhone's tree in the vocabulary of the Tools' accessibility tree (the
/// roles the canonical tree builder reads: the AX role strings the simulator reports). Frames stay
/// in the UI's own space, in points.
#[derive(Debug, Clone, PartialEq)]
pub struct IosDeviceAccessibilityTreeNode {
    pub index: usize,
    pub parent_index: Option<usize>,
    pub depth: usize,
    /// An `AX…` role (`AXButton`, `AXStaticText`, …), from the element's `XCUIElementType`.
    pub role: String,
    pub subrole: Option<String>,
    pub label: Option<String>,
    pub identifier: Option<String>,
    /// Never set on a secure field.
    pub value: Option<String>,
    pub placeholder: Option<String>,
    pub frame_in_screen_points: Option<ScreenRect>,
    pub activation_point_in_screen_points: Option<ScreenPoint>,
    pub enabled: bool,
    pub focused: Option<bool>,
    pub selected: bool,
    pub traits_raw: u64,
    pub secure: bool,
    pub heading: bool,
    pub checkable: bool,
    /// Only on a checkable node whose value is `1` or `0`.
    pub checked: Option<bool>,
    /// The phone's own type, kept for `nativeRole` (`automation:<XCUIElementType raw value>`).
    pub native_role: String,
}

impl IosDeviceAccessibilityTreeNode {
    /// An enabled root element with a role and nothing else; set the other fields on the result.
    pub fn new(index: usize, role: impl Into<String>) -> Self {
        Self {
            index,
            parent_index: None,
            depth: 0,
            role: role.into(),
            subrole: None,
            label: None,
            identifier: None,
            value: None,
            placeholder: None,
            frame_in_screen_points: None,
            activation_point_in_screen_points: None,
            enabled: true,
            focused: None,
            selected: false,
            traits_raw: 0,
            secure: false,
            heading: false,
            checkable: false,
            checked: None,
            native_role: "automation:0".to_owned(),
        }
    }
}

/// A read of the app's tree: the nodes (pre-order, `parent_index` into the list), where the keyboard
/// is drawn, and the geometry the Session reports.
#[derive(Debug, Clone, PartialEq)]
pub struct IosDeviceAccessibilityTreeReading {
    pub application_id: String,
    pub geometry: ScreenGeometry,
    pub nodes: Vec<IosDeviceAccessibilityTreeNode>,
    /// `node_limit`, `depth_limit` or `time_budget` when a bound cut the walk; `None` when complete.
    pub truncation_reason: Option<String>,
    /// The keyboard container's frame, or the union of the keys' when the phone shows no container;
    /// `None` without keys.
    pub keyboard_frame: Option<ScreenRect>,
}

/// What is at a point of the panel: the element (any process may draw there) and the geometry.
#[derive(Debug, Clone, PartialEq)]
pub struct IosDeviceAccessibilityHitReading {
    pub geometry: ScreenGeometry,
    pub node: Option<IosDeviceAccessibilityTreeNode>,
    /// The selected application or SpringBoard when it owns the hit. Other processes
    /// have no known application identifier.
    pub application_id: Option<String>,
}

/// The accessibility tree and hit test of a physical iPhone as the Tools provider borrows them from
/// the Session's connection.
#[async_trait]
pub trait IosDeviceAccessibilityTreeConnection: Send + Sync {
    /// The tree of the one named, else the one in front of the device, else the Session's selected
    /// one. Refuses `device_locked`, `application_not_running` and `application_not_foreground`.
    async fn read_accessibility_tree(
        &self,
        application_id: Option<&str>,
    ) -> TrailResult<IosDeviceAccessibilityTreeReading>;

    /// The element at `point`, normalized in the panel as the mirror and the screenshot show it.
    async fn accessibility_hit_test(&self, point: NormalizedPoint) -> TrailResult<IosDeviceAccessibilityHitReading>;
}

/// The restart of the phone's accessibility daemon. Refuses with `confirmation_required` unless the
/// Session's confirmation for it is granted; nothing is killed then.
#[async_trait]
pub trait IosDeviceAccessibilityServiceRestarting: Send + Sync {
    async fn restart_accessibility_service(&self) -> TrailResult<IosDeviceAccessibilityRestartResult>;
}
