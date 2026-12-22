//! The perception the daemon serves, built by the real Runtime projection over a platform tree.

use std::collections::HashMap;
use std::sync::Arc;

use serde_json::{Value, json};
use trail_api::ProtocolVersion;
use trail_base::{DeviceId, DeviceNamespace};
use trail_daemon_application::{DaemonApplication, DaemonApplicationConfiguration};
use trail_daemon_operations::{OperationBody, OperationReply, OperationRequest, OperationServices, OperationTable};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_runtime::{
    AgentPerceptionProjector, DevicePhysicalOrientation, PerceptionRole, PlatformPerceptionNode,
    PlatformPerceptionObservation, PlatformScreenshot, ScreenGeometry, ScreenPixelSize, ScreenRect,
};
use trail_session::testing::{FakeIdGenerator, FakeOutputFixture, FakeRuntimeClock, FakeSessionAdapter};

use crate::support::png_of;

const APPLICATION: &str = "com.example.app";

/// The long label the agent projection cuts.
fn long_label() -> String {
    "Termos e condições ".repeat(6)
}

/// application, unlabeled container, then a button, a container with a nested button, and a label.
/// The scaffolding the agent projection removes makes its surviving elements non-contiguous in the
/// canonical tree. `extra` adds a long button, a text below the viewport and the keyboard.
fn tree(geometry: ScreenGeometry, extra: bool) -> Vec<PlatformPerceptionNode> {
    let viewport = geometry.viewport_in_screen_points;
    let rect = |y: f64| ScreenRect::new(20.0, y, 200.0, 44.0).unwrap();
    let node = |index, parent, role, platform_role: &str, label: Option<&str>, frame| {
        let mut node = PlatformPerceptionNode::new(index, parent, role, platform_role, frame, true);
        node.label = label.map(str::to_owned);
        node
    };
    let mut nodes = vec![
        node(0, None, PerceptionRole::Application, "Application", None, viewport),
        node(1, Some(0), PerceptionRole::Other, "Other", None, viewport),
        node(2, Some(1), PerceptionRole::Button, "Button", Some("Continue"), rect(100.0)),
        node(3, Some(1), PerceptionRole::Other, "Other", None, rect(200.0)),
        node(4, Some(3), PerceptionRole::Button, "Button", Some("Cancel"), rect(220.0)),
        node(5, Some(1), PerceptionRole::Text, "StaticText", Some("Welcome"), rect(300.0)),
    ];
    nodes[2].accessibility_identifier = Some("continue".to_owned());
    if extra {
        let long = long_label();
        nodes.extend([
            node(6, Some(1), PerceptionRole::Button, "Button", Some(&long), rect(400.0)),
            node(7, Some(1), PerceptionRole::Text, "StaticText", Some("Footer"), rect(1_000.0)),
            node(8, Some(1), PerceptionRole::Keyboard, "Keyboard", None, rect(600.0)),
            node(9, Some(8), PerceptionRole::Key, "Key", Some("q"), rect(600.0)),
        ]);
    }
    nodes
}

/// The body of `capturePerceptionSnapshot`; `None` asks for no projection.
async fn snapshot(projection: Option<&str>, extra: bool) -> Value {
    let geometry = ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, 400.0, 800.0).unwrap(),
        Some(ScreenPixelSize::new(1_200, 2_400).unwrap()),
        3.0,
        Some(DevicePhysicalOrientation::Portrait),
        None,
        None,
    )
    .unwrap();
    let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "wire-contract-device").unwrap();
    let mut device =
        DeviceDescriptorInit::new(device_id.clone(), "Wire iPhone", "iOS Test", DeviceObservedState::Started, 100);
    device.boot_identity = Some("wire-contract-boot".to_owned());
    let output = FakeOutputFixture::new(
        geometry.clone(),
        PlatformScreenshot::new(png_of(1_200, 2_400), geometry.clone(), "b".repeat(64)).unwrap(),
        HashMap::from([(
            APPLICATION.to_owned(),
            PlatformPerceptionObservation::new(APPLICATION, geometry.clone(), tree(geometry, extra)),
        )]),
    );
    let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
        "fake-wire-contract",
        DeviceNamespace::IosSimulator,
        vec![DeviceDescriptor::new(device).unwrap()],
        Some(output),
        None,
        None,
    ));
    let mut configuration = DaemonRuntimeServiceConfiguration::new("wire-contract", vec![adapter]);
    configuration.clock = Arc::new(FakeRuntimeClock::new(1_000));
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    let runtime = DaemonRuntimeService::new(configuration).unwrap();
    let directory = tempfile::tempdir().unwrap();
    let application = DaemonApplication::new(DaemonApplicationConfiguration::new(
        runtime,
        directory.path().join("data"),
        directory.path().join("cache"),
    ));
    let table = OperationTable::new(OperationServices { application: application.clone(), remote_access: None });

    let mut body = json!({
        "deviceId": device_id.to_string(),
        "clientKind": "test",
        "clientInstanceId": "wire-contract",
        "applicationId": APPLICATION,
    });
    if let Some(projection) = projection {
        body["projection"] = json!(projection);
    }
    let request = OperationRequest {
        path: HashMap::new(),
        query: HashMap::new(),
        body: body.to_string().into_bytes(),
        correlation_id: "corr-wire-contract".to_owned(),
        protocol_version: ProtocolVersion::CURRENT,
        client_name: None,
        through_remote: false,
    };
    let reply = table.serve("capturePerceptionSnapshot", request).expect("the daemon serves this operation").await;
    application.begin_shutdown().await;
    match reply.unwrap() {
        OperationReply { status: 200, body: OperationBody::Json(body), .. } => body,
        other => panic!("expected a JSON body, got {other:?}"),
    }
}

fn elements(snapshot: &Value) -> &[Value] {
    snapshot["elements"].as_array().expect("elements")
}

fn texts<'a>(snapshot: &'a Value, key: &str) -> Vec<Option<&'a str>> {
    elements(snapshot).iter().map(|element| element[key].as_str()).collect()
}

#[tokio::test]
async fn the_agent_projection_crosses_the_wire_as_a_flat_stable_id_grounded_list() {
    let agent = snapshot(Some("agent"), false).await;

    assert_eq!(agent["projection"], "agent");
    assert_eq!(texts(&agent, "label"), [Some("Continue"), Some("Cancel"), Some("Welcome")]);
    assert_eq!(texts(&agent, "elementId"), [Some("node-0"), Some("node-1"), Some("node-2")]);
    for element in elements(&agent) {
        assert!(element.get("parentElementId").is_none());
        assert_eq!(element["depth"].as_i64().unwrap_or(0), 0);
        assert!(element["stableId"].as_str().unwrap().starts_with("stable-"));
    }
    // Scaffolding filtered on purpose is not truncation.
    assert_eq!(agent["omittedElementCount"].as_i64().unwrap_or(0), 0);
    assert_eq!(agent["truncated"], false);
    assert_eq!(agent["quality"], "complete");
    assert!(agent.get("offscreen").is_none());
    assert_eq!(agent["metadata"]["correlationId"], "corr-wire-contract");
}

#[tokio::test]
async fn clipped_text_and_offscreen_hints_cross_the_wire() {
    let agent = snapshot(Some("agent"), true).await;

    let clipped = elements(&agent).iter().find(|element| element.get("clippedFields").is_some()).expect("clipped");
    assert_eq!(clipped["clippedFields"], json!(["label"]));
    let label = clipped["label"].as_str().unwrap();
    assert_eq!(label.chars().count(), 80);
    assert!(label.ends_with('…'));
    assert!(!texts(&agent, "label").contains(&Some("Footer")));
    assert_eq!(agent["offscreen"][0], json!({ "side": "below", "count": 1, "labels": ["Footer"] }));
    assert_eq!(agent["truncated"], false);
    assert_eq!(agent["keyboardVisible"], true);
    assert_eq!(agent["readiness"], "ready");
    assert!(!texts(&agent, "role").iter().any(|role| matches!(role, Some("key" | "keyboard"))));
}

#[tokio::test]
async fn the_canonical_projection_crosses_the_wire_as_the_full_preorder_tree() {
    for projection in [None, Some("canonical")] {
        let canonical = snapshot(projection, false).await;

        assert_eq!(canonical["projection"], "canonical", "{projection:?}");
        assert_eq!(
            texts(&canonical, "parentElementId"),
            [None, Some("node-0"), Some("node-1"), Some("node-1"), Some("node-3"), Some("node-1")]
        );
        let depths: Vec<_> = elements(&canonical).iter().map(|element| element["depth"].as_i64()).collect();
        assert_eq!(depths, [0, 1, 2, 2, 3, 2].map(Some));
        assert_eq!(canonical["omittedElementCount"].as_i64().unwrap_or(0), 0);
        assert_eq!(canonical["truncated"], false);
    }
}

#[tokio::test]
async fn an_agent_stable_id_is_the_canonical_ones_prefix_so_agent_references_ground_on_the_tree() {
    let agent = snapshot(Some("agent"), false).await;
    let canonical = snapshot(Some("canonical"), false).await;
    let by_stable_id: HashMap<String, &Value> = elements(&canonical)
        .iter()
        .map(|element| (AgentPerceptionProjector::agent_stable_id(element["stableId"].as_str().unwrap()), element))
        .collect();

    for element in elements(&agent) {
        let grounded = by_stable_id[element["stableId"].as_str().unwrap()];
        assert_eq!(grounded["label"], element["label"]);
        assert_eq!(grounded["frameInScreenPoints"], element["frameInScreenPoints"]);
    }
    assert_eq!(agent["semanticFingerprint"], canonical["semanticFingerprint"]);
}
