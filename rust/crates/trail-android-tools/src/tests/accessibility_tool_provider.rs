//! The Runner's assistive tree as Trail's accessibility contract, and what the catalog says of it.

use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use trail_android_runner::{
    AndroidRunnerAccessibilityHitTest, AndroidRunnerAccessibilityNode, AndroidRunnerAccessibilitySnapshot,
    AndroidRunnerAccessibilityToolsConnection, AndroidRunnerClipboardToolsConnection,
};
use trail_base::{Capabilities, CapabilityRequest, TrailResult};
use trail_runtime::{
    DeviceSessionConnection, NormalizedPoint, ScreenGeometry, ScreenPixelSize, ScreenRect, SessionTeardownReport,
};
use trail_tools::{
    AccessibilityToolProvider, ToolCapabilityAvailability, ToolCapabilityId, ToolCapabilityStatus,
    ToolOperationAvailability, accessibility_limits,
};

use super::support::{FakeAdb, Session, provider, provider_without_sdk, toolbox};

struct AccessibilityRunner {
    geometry: ScreenGeometry,
    nodes: Vec<AndroidRunnerAccessibilityNode>,
    hit_point: Mutex<Option<NormalizedPoint>>,
    tree_bounds: Mutex<Option<(i64, i64)>>,
}

#[async_trait]
impl AndroidRunnerAccessibilityToolsConnection for AccessibilityRunner {
    async fn capture_accessibility_tree(
        &self,
        maximum_node_count: i64,
        maximum_depth: i64,
    ) -> TrailResult<AndroidRunnerAccessibilitySnapshot> {
        *self.tree_bounds.lock().unwrap() = Some((maximum_node_count, maximum_depth));
        Ok(AndroidRunnerAccessibilitySnapshot {
            geometry: self.geometry.clone(),
            nodes: self.nodes.clone(),
            application_id: None,
            truncation_reason: None,
        })
    }

    async fn hit_test_accessibility(
        &self,
        point: NormalizedPoint,
        maximum_node_count: i64,
        maximum_depth: i64,
    ) -> TrailResult<AndroidRunnerAccessibilityHitTest> {
        *self.hit_point.lock().unwrap() = Some(point);
        *self.tree_bounds.lock().unwrap() = Some((maximum_node_count, maximum_depth));
        Ok(AndroidRunnerAccessibilityHitTest { geometry: self.geometry.clone(), node: self.nodes.last().cloned() })
    }
}

#[async_trait]
impl AndroidRunnerClipboardToolsConnection for AccessibilityRunner {
    async fn read_clipboard(&self) -> TrailResult<String> {
        Ok("seed".to_owned())
    }

    async fn write_clipboard(&self, text: String) -> TrailResult<usize> {
        Ok(text.len())
    }
}

struct AccessibilityConnection(Arc<AccessibilityRunner>);

impl Capabilities for AccessibilityConnection {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn AndroidRunnerAccessibilityToolsConnection>(|| self.0.clone());
        request.offer::<dyn AndroidRunnerClipboardToolsConnection>(|| self.0.clone());
    }
}

#[async_trait]
impl DeviceSessionConnection for AccessibilityConnection {
    async fn ping(&self) -> TrailResult<()> {
        Ok(())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }
}

fn node(index: i64, parent_index: Option<i64>, role: &str) -> AndroidRunnerAccessibilityNode {
    AndroidRunnerAccessibilityNode {
        index,
        parent_index,
        depth: index,
        role: Some(role.to_owned()),
        subrole: None,
        label: None,
        identifier: None,
        value: None,
        help: None,
        placeholder: None,
        role_description: None,
        frame_in_screen_points: None,
        enabled: Some(true),
        focused: Some(false),
        selected: Some(false),
        traits_raw: None,
        secure: false,
        heading: None,
        checkable: None,
        checked: None,
        class_name: None,
        package_name: None,
    }
}

fn runner() -> Arc<AccessibilityRunner> {
    let viewport = ScreenRect::new(0.0, 0.0, 360.0, 800.0).unwrap();
    let geometry =
        ScreenGeometry::new(viewport, Some(ScreenPixelSize::new(1080, 2400).unwrap()), 3.0, None, None, None).unwrap();
    let mut root = node(0, None, "android.widget.FrameLayout");
    root.label = Some("Checkout".to_owned());
    root.identifier = Some("app:id/root".to_owned());
    root.role_description = Some("screen".to_owned());
    root.frame_in_screen_points = Some(viewport);
    let mut password = node(1, Some(0), "android.widget.EditText");
    password.subrole = Some("password".to_owned());
    password.label = Some("Password".to_owned());
    password.identifier = Some("app:id/password".to_owned());
    password.help = Some("Required".to_owned());
    password.placeholder = Some("Enter password".to_owned());
    password.role_description = Some("edit box".to_owned());
    password.frame_in_screen_points = Some(ScreenRect::new(24.0, 120.0, 312.0, 48.0).unwrap());
    password.focused = Some(true);
    password.secure = true;
    Arc::new(AccessibilityRunner {
        geometry,
        nodes: vec![root, password],
        hit_point: Mutex::default(),
        tree_bounds: Mutex::default(),
    })
}

async fn open(runner: &Arc<AccessibilityRunner>) -> Session {
    Session::open_connection(Arc::new(AccessibilityConnection(runner.clone()))).await
}

fn operation<'a>(capability: &'a ToolCapabilityAvailability, id: &str) -> &'a ToolOperationAvailability {
    capability.operations.iter().find(|operation| operation.id == id).unwrap()
}

#[tokio::test]
async fn the_runners_tree_maps_to_the_trail_accessibility_contract() {
    let runner = runner();
    let session = open(&runner).await;
    let provider = provider_without_sdk();

    let payload = provider.accessibility_tree(&session.context()).await.unwrap();

    assert_eq!(payload.nodes.len(), 2);
    assert_eq!(payload.nodes[0].role.as_deref(), Some("android.widget.FrameLayout"));
    assert_eq!(payload.nodes[1].parent_index, Some(0));
    assert_eq!(payload.nodes[1].identifier.as_deref(), Some("app:id/password"));
    assert!(payload.nodes[1].secure);
    assert_eq!(payload.nodes[1].value, None);
    assert_eq!(payload.geometry.scale, 3.0);
    assert_eq!(
        *runner.tree_bounds.lock().unwrap(),
        Some((accessibility_limits::MAXIMUM_NODE_COUNT as i64, accessibility_limits::MAXIMUM_DEPTH as i64))
    );
}

#[tokio::test]
async fn a_hit_test_forwards_the_exact_point_and_returns_the_assistive_node() {
    let runner = runner();
    let session = open(&runner).await;
    let provider = provider_without_sdk();
    let point = NormalizedPoint::new(0.5, 0.18).unwrap();

    let payload = provider.accessibility_hit_test(point, &session.context()).await.unwrap();

    let node = payload.node.unwrap();
    assert_eq!(node.identifier.as_deref(), Some("app:id/password"));
    assert!(node.secure);
    assert_eq!(*runner.hit_point.lock().unwrap(), Some(point));
}

#[test]
fn without_adb_the_tree_stays_ready_and_the_settings_say_why_they_are_not() {
    let accessibility = provider_without_sdk().accessibility_capability(true);

    assert_eq!(accessibility.status, ToolCapabilityStatus::Degraded);
    assert!(accessibility.diagnostic.is_some());
    assert_eq!(operation(&accessibility, "tree").status, ToolCapabilityStatus::Ready);
    assert_eq!(operation(&accessibility, "hitTest").status, ToolCapabilityStatus::Ready);
    assert_eq!(operation(&accessibility, "settings.read").status, ToolCapabilityStatus::Unavailable);
    assert!(operation(&accessibility, "settings.read").diagnostic.is_some());
}

#[test]
fn with_adb_the_settings_are_ready() {
    let accessibility = provider(FakeAdb::new()).accessibility_capability(true);

    assert_eq!(accessibility.status, ToolCapabilityStatus::Ready);
    assert_eq!(accessibility.diagnostic, None);
    assert_eq!(operation(&accessibility, "tree").status, ToolCapabilityStatus::Ready);
    assert_eq!(operation(&accessibility, "settings.read").status, ToolCapabilityStatus::Ready);
    assert_eq!(operation(&accessibility, "settings.read").diagnostic, None);
}

#[tokio::test]
async fn capability_discovery_probes_the_runner_of_the_active_session() {
    let session = open(&runner()).await;
    let toolbox = toolbox(provider_without_sdk());

    let report = toolbox.capabilities(session.handle.access()).await.unwrap();

    let capability = |id| report.capabilities.iter().find(|capability| capability.id == id).unwrap();
    let accessibility = capability(ToolCapabilityId::Accessibility);
    assert_eq!(accessibility.status, ToolCapabilityStatus::Degraded);
    assert_eq!(operation(accessibility, "tree").status, ToolCapabilityStatus::Ready);
    assert_eq!(operation(accessibility, "hitTest").status, ToolCapabilityStatus::Ready);
    assert_eq!(operation(accessibility, "settings.read").status, ToolCapabilityStatus::Unavailable);
    let clipboard = capability(ToolCapabilityId::Clipboard);
    assert_eq!(clipboard.status, ToolCapabilityStatus::Ready);
    assert!(clipboard.operations.iter().all(|operation| operation.status == ToolCapabilityStatus::Ready));
}
