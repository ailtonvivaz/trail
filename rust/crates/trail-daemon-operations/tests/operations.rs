//! The operations from a JSON request to a JSON reply, over a fake device.

use std::collections::HashMap;
use std::sync::Arc;

use serde_json::{Value, json};
use trail_api::ProtocolVersion;
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode};
use trail_daemon_application::{DaemonApplication, DaemonApplicationConfiguration};
use trail_daemon_operations::{
    OperationBody, OperationFailure, OperationReply, OperationRequest, OperationResult, OperationServices,
    OperationTable,
};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_runtime::{
    DevicePhysicalOrientation, InputResolution, InputResolutionMethod, NormalizedPoint, PerceptionRole,
    PlatformActionResult, PlatformPerceptionNode, PlatformPerceptionObservation, PlatformScreenshot, ScreenGeometry,
    ScreenPixelSize, ScreenRect, SessionLifecycleState,
};
use trail_session::testing::{
    FakeIdGenerator, FakeInputFixture, FakeOutputFixture, FakeSessionAdapter, FakeSessionStage,
};

const DEVICE: &str = "ios-simulator:daemon-operations-device";
const APPLICATION: &str = "com.example.app";
const ACTION: &str = "11111111-2222-4333-8444-555555555555";
const CORRELATION: &str = "corr-operations";

struct Daemon {
    adapter: Arc<FakeSessionAdapter>,
    application: Arc<DaemonApplication>,
    table: OperationTable,
    _directory: tempfile::TempDir,
}

fn screen() -> ScreenGeometry {
    ScreenGeometry::new(
        ScreenRect::new(10.0, 20.0, 100.0, 200.0).unwrap(),
        Some(ScreenPixelSize::new(200, 400).unwrap()),
        2.0,
        Some(DevicePhysicalOrientation::Portrait),
        None,
        None,
    )
    .unwrap()
}

fn png() -> Vec<u8> {
    let mut png = vec![137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13];
    png.extend(b"IHDR");
    png.extend(200_u32.to_be_bytes());
    png.extend(400_u32.to_be_bytes());
    png
}

/// An application whose only control is a button labelled `label`.
fn observation(label: &str) -> PlatformPerceptionObservation {
    let geometry = screen();
    let root = PlatformPerceptionNode::new(
        0,
        None,
        PerceptionRole::Application,
        "Application",
        geometry.viewport_in_screen_points,
        true,
    );
    let mut button = PlatformPerceptionNode::new(
        1,
        Some(0),
        PerceptionRole::Button,
        "Button",
        ScreenRect::new(20.0, 40.0, 80.0, 44.0).unwrap(),
        true,
    );
    button.accessibility_identifier = Some("continue".to_owned());
    button.label = Some(label.to_owned());
    button.focused = Some(false);
    button.selected = Some(false);
    PlatformPerceptionObservation::new(APPLICATION, geometry, vec![root, button])
}

fn tapped() -> PlatformActionResult {
    let mut resolution = InputResolution::new(InputResolutionMethod::ExplicitPoint);
    resolution.point = Some(NormalizedPoint::new(0.25, 0.75).unwrap());
    resolution.geometry = Some(screen());
    PlatformActionResult {
        resolution: Some(resolution),
        resolution_nanoseconds: 20,
        dispatch_nanoseconds: 30,
        touches: Vec::new(),
    }
}

impl Daemon {
    fn new() -> Self {
        Self::with_input(FakeInputFixture::with_result(tapped()))
    }

    fn with_input(input: FakeInputFixture) -> Self {
        let device_id = DeviceId::parse(DEVICE).unwrap();
        let mut device = DeviceDescriptorInit::new(device_id, "iPhone", "iOS Test", DeviceObservedState::Started, 100);
        device.boot_identity = Some("daemon-operations-boot".to_owned());
        let output = FakeOutputFixture::new(
            screen(),
            PlatformScreenshot::new(png(), screen(), "a".repeat(64)).unwrap(),
            HashMap::from([(APPLICATION.to_owned(), observation("Continue"))]),
        );
        let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
            "fake-ios-simulator",
            DeviceNamespace::IosSimulator,
            vec![DeviceDescriptor::new(device).unwrap()],
            Some(output),
            Some(input),
            None,
        ));
        let mut configuration = DaemonRuntimeServiceConfiguration::new("daemon-operations", vec![adapter.clone()]);
        configuration.id_generator = Arc::new(FakeIdGenerator::new());
        let runtime = DaemonRuntimeService::new(configuration).unwrap();
        let directory = tempfile::tempdir().unwrap();
        let application = DaemonApplication::new(DaemonApplicationConfiguration::new(
            runtime,
            directory.path().join("data"),
            directory.path().join("cache"),
        ));
        let table = OperationTable::new(OperationServices { application: application.clone() });
        Self { adapter, application, table, _directory: directory }
    }

    async fn serve(&self, operation_id: &str, body: &Value) -> OperationResult {
        self.serve_bytes(operation_id, body.to_string().into_bytes()).await
    }

    async fn serve_bytes(&self, operation_id: &str, body: Vec<u8>) -> OperationResult {
        let request = OperationRequest {
            path: HashMap::new(),
            query: HashMap::new(),
            body,
            correlation_id: CORRELATION.to_owned(),
            protocol_version: ProtocolVersion::CURRENT,
            client_name: Some("Ada".to_owned()),
            through_remote: false,
        };
        self.table.serve(operation_id, request).expect("the daemon serves this operation").await
    }

    /// The JSON body of a 200.
    async fn json(&self, operation_id: &str, body: &Value) -> Value {
        match self.serve(operation_id, body).await.unwrap() {
            OperationReply { status: 200, body: OperationBody::Json(body), .. } => body,
            other => panic!("expected a JSON body, got {other:?}"),
        }
    }

    async fn refusal(&self, operation_id: &str, body: &Value) -> TrailError {
        match self.serve(operation_id, body).await {
            Err(OperationFailure::Trail(error)) => error,
            other => panic!("expected a refusal, got {other:?}"),
        }
    }

    fn count(&self, stage: FakeSessionStage) -> usize {
        self.adapter.recorded_events().iter().filter(|event| event.stage == stage).count()
    }

    /// The Session is ready and nobody holds it.
    fn assert_idle(&self) {
        let sessions = self.application.session_snapshots().unwrap();
        assert_eq!(sessions[0].state, SessionLifecycleState::Ready);
        assert_eq!(sessions[0].refcount, 0);
        assert_eq!(sessions[0].owners, []);
        assert_eq!(sessions[0].claims, []);
        assert_eq!(sessions[0].last_failure, None);
    }
}

fn client(extra: Value) -> Value {
    let mut body = json!({ "deviceId": DEVICE, "clientKind": "test", "clientInstanceId": "daemon-operations-tests" });
    body.as_object_mut().unwrap().extend(extra.as_object().cloned().unwrap_or_default());
    body
}

fn policy(mode: &str) -> Value {
    json!({
        "mode": mode,
        "timeoutMilliseconds": 500,
        "pollIntervalMilliseconds": 10,
        "quietWindowMilliseconds": 20,
    })
}

fn tap(completion: Value) -> Value {
    client(json!({
        "actionId": ACTION,
        "action": { "scope": "physical", "kind": "tap", "point": { "x": 0.25, "y": 0.75 } },
        "completion": completion,
    }))
}

#[tokio::test]
async fn health_and_the_device_list_answer_the_contract() {
    let daemon = Daemon::new();
    let health = daemon.json("getHealth", &Value::Null).await;
    assert_eq!(health["daemonBootId"], "daemon-operations");
    assert_eq!(
        health["metadata"],
        json!({ "correlationId": CORRELATION, "protocolVersion": { "major": 0, "minor": 5 } })
    );

    let list = daemon.json("listDevices", &Value::Null).await;
    assert_eq!(list["devices"][0]["deviceId"], DEVICE);
    assert_eq!(list["devices"][0]["name"], "iPhone");
    assert_eq!(list["devices"].as_array().unwrap().len(), 1);
    assert_eq!(list["metadata"]["correlationId"], CORRELATION);

    daemon.application.begin_shutdown().await;
    let refused = daemon.refusal("getHealth", &Value::Null).await;
    assert_eq!(refused.code, TrailErrorCode::DaemonUnavailable);
    assert_eq!(refused.message, "The daemon is draining or stopped.");
    assert!(refused.retryable);
}

#[tokio::test]
async fn the_screen_its_image_and_what_is_on_it_share_one_session() {
    let daemon = Daemon::new();
    let info = daemon.json("getScreenInfo", &client(json!({}))).await;
    assert_eq!(info["geometry"]["viewportInScreenPoints"], json!({ "x": 10, "y": 20, "width": 100, "height": 200 }));
    assert_eq!(info["geometry"]["pixelSize"], json!({ "width": 200, "height": 400 }));
    assert_eq!(info["geometry"]["orientation"], "portrait");
    assert_eq!(info["geometry"]["devicePhysicalOrientation"], "portrait");
    assert_eq!(info["metadata"]["correlationId"], CORRELATION);

    let image = daemon.serve("captureScreenImage", &client(json!({}))).await.unwrap();
    assert_eq!(image.status, 200);
    assert_eq!(image.body, OperationBody::Bytes { content_type: "image/png".to_owned(), data: png() });
    let header = |name: &str| {
        let found = image.headers.iter().find(|(header, _)| header.eq_ignore_ascii_case(name));
        found.map(|(_, value)| value.as_str())
    };
    assert_eq!(header("X-Trail-Correlation-ID"), Some(CORRELATION));
    assert_eq!(header("X-Trail-Device-ID"), Some("ios-simulator%3Adaemon-operations-device"));
    assert_eq!(header("X-Trail-Session-ID"), info["sessionId"].as_str());
    assert_eq!(header("X-Trail-Session-Generation"), Some("1"));
    assert_eq!(header("X-Trail-Viewport-Width"), Some("100.0"));
    assert_eq!(header("X-Trail-Pixel-Height"), Some("400"));
    assert_eq!(header("X-Trail-Screen-Scale"), Some("2.0"));
    assert_eq!(header("X-Trail-Screen-Orientation"), Some("portrait"));
    assert_eq!(header("X-Trail-Content-SHA256"), Some("a".repeat(64).as_str()));

    let snapshot = daemon.json("capturePerceptionSnapshot", &client(json!({ "applicationId": APPLICATION }))).await;
    assert_eq!(snapshot["applicationId"], APPLICATION);
    assert_eq!(snapshot["sessionId"], info["sessionId"]);
    assert_eq!(snapshot["generation"], info["generation"]);
    assert_eq!(snapshot["quality"], "complete");
    assert_eq!(snapshot["truncated"], false);
    let elements = snapshot["elements"].as_array().unwrap();
    let ids: Vec<_> = elements.iter().map(|element| element["elementId"].as_str().unwrap()).collect();
    assert_eq!(ids, ["node-0", "node-1"]);
    assert_eq!(elements[1]["parentElementId"], "node-0");
    assert_eq!(elements[1]["role"], "button");

    daemon.assert_idle();
    assert_eq!(daemon.count(FakeSessionStage::Screen), 1);
    assert_eq!(daemon.count(FakeSessionStage::Screenshot), 1);
    assert_eq!(daemon.count(FakeSessionStage::Perception), 1);
    daemon.application.begin_shutdown().await;
}

#[tokio::test]
async fn an_application_in_the_background_is_refused_and_the_session_stays() {
    let daemon = Daemon::new();
    let refused = daemon
        .refusal("capturePerceptionSnapshot", &client(json!({ "applicationId": "com.example.background" })))
        .await;
    assert_eq!(refused.code, TrailErrorCode::ApplicationNotForeground);
    daemon.assert_idle();
    daemon.application.begin_shutdown().await;
}

#[tokio::test]
async fn a_tap_is_one_mutation_and_answers_its_whole_receipt() {
    let daemon = Daemon::new();
    let reply = daemon.json("performInputAction", &tap(policy("dispatch"))).await;
    let receipt = &reply["receipt"];
    assert_eq!(receipt["actionId"], ACTION);
    assert_eq!(receipt["deviceId"], DEVICE);
    assert_eq!(receipt["kind"], "tap");
    assert_eq!(receipt["scope"], "physical");
    assert_eq!(receipt["outcome"], "performed");
    assert_eq!(receipt["action"]["point"], json!({ "x": 0.25, "y": 0.75 }));
    assert_eq!(receipt["resolution"]["method"], "explicitPoint");
    assert_eq!(receipt["resolution"]["point"], json!({ "x": 0.25, "y": 0.75 }));
    assert_eq!(receipt["sequence"], 1);
    assert_eq!(reply["metadata"]["correlationId"], CORRELATION);
    daemon.assert_idle();
    assert_eq!(daemon.count(FakeSessionStage::Input), 1);
    daemon.application.begin_shutdown().await;
}

#[tokio::test]
async fn a_scroll_answers_where_it_ended_or_why_it_could_not() {
    let daemon = Daemon::new();
    // The element is on the screen already: nothing to swipe.
    let until = json!({ "query": { "accessibilityIdentifier": "continue" }, "until": "appears" });
    let request = client(json!({ "applicationId": APPLICATION, "until": until, "perceptionProjection": "agent" }));
    let reply = daemon.json("scrollUntil", &request).await;
    assert_eq!((&reply["deviceId"], &reply["applicationId"]), (&json!(DEVICE), &json!(APPLICATION)));
    assert_eq!(reply["scroll"], json!({ "swipes": 0, "direction": "auto", "reachedEnd": false }));
    assert_eq!((&reply["element"]["until"], &reply["element"]["satisfied"]), (&json!("appears"), &json!(true)));
    assert_eq!(reply["terminalSnapshot"]["applicationId"], APPLICATION);
    assert_eq!(reply["metadata"]["correlationId"], CORRELATION);

    let page = client(json!({ "applicationId": APPLICATION, "direction": "down" }));
    let refused = daemon.refusal("scrollUntil", &page).await;
    assert_eq!(refused.code, TrailErrorCode::ScrollContainerNotFound);
    assert_eq!(
        refused.message,
        "Nothing on screen scrolls; Trail does not swipe blind. Name the container with `within`."
    );
    assert_eq!((refused.detail_value("swipes"), refused.detail_value("direction")), (Some("0"), Some("down")));
    assert_eq!(daemon.count(FakeSessionStage::Input), 0);
    daemon.assert_idle();
    daemon.application.begin_shutdown().await;
}

#[tokio::test]
async fn a_target_that_is_not_there_keeps_its_error_and_the_session() {
    let daemon = Daemon::with_input(FakeInputFixture::with_operation(|_| {
        Err(TrailError::new(TrailErrorCode::TargetNotFound, "No exact target matched.").detail("actionId", ACTION))
    }));
    let refused = daemon.refusal("performInputAction", &tap(policy("dispatch"))).await;
    assert_eq!(refused.code, TrailErrorCode::TargetNotFound);
    assert_eq!(refused.detail_value("actionId"), Some(ACTION));
    daemon.assert_idle();
    daemon.application.begin_shutdown().await;
}

#[tokio::test]
async fn an_action_and_a_wait_say_what_changed_on_the_screen() {
    let daemon = Daemon::new();
    let (before, after) = (observation("Before"), observation("After"));
    daemon.adapter.set_perception_sequence(vec![before.clone(), after.clone()], APPLICATION);
    let mut completion = policy("change");
    completion["applicationId"] = json!(APPLICATION);
    let reply = daemon.json("performInputAction", &tap(completion.clone())).await;
    let settled = &reply["receipt"]["synchronization"];
    assert_eq!(settled["terminal"], "changed");
    assert_eq!(settled["signal"], "semantic");
    assert_eq!(settled["baseline"]["deviceId"], DEVICE);
    assert_ne!(settled["terminalSnapshot"]["semanticFingerprint"], settled["baseline"]["semanticFingerprint"]);

    daemon.adapter.set_perception_sequence(vec![after, before], APPLICATION);
    let wait = client(json!({ "applicationId": APPLICATION, "policy": completion }));
    let result = daemon.json("waitForSynchronization", &wait).await["result"].clone();
    assert_eq!(result["terminal"], "changed");
    assert_eq!(result["signal"], "semantic");
    assert_eq!(result["changed"], true);
    assert_eq!(result["observationCount"], 1);
    daemon.assert_idle();
    daemon.application.begin_shutdown().await;
}

#[tokio::test]
async fn a_client_names_a_device_as_a_person_does_and_never_as_the_daemon() {
    let daemon = Daemon::new();
    let mut named = client(json!({}));
    named["deviceId"] = json!("iPhone");
    assert_eq!(daemon.json("getScreenInfo", &named).await["deviceId"], DEVICE);

    let mut unknown = client(json!({}));
    unknown["deviceId"] = json!("Pixel 9");
    assert_eq!(daemon.refusal("getScreenInfo", &unknown).await.code, TrailErrorCode::DeviceNotFound);

    let mut daemon_kind = client(json!({}));
    daemon_kind["clientKind"] = json!("daemon");
    let refused = daemon.refusal("getScreenInfo", &daemon_kind).await;
    assert_eq!(refused.code, TrailErrorCode::InvalidArgument);
    assert_eq!(refused.detail_value("field"), Some("clientKind"));
    daemon.application.begin_shutdown().await;
}

#[tokio::test]
async fn a_body_that_is_not_the_operations_input_is_a_mismatch() {
    let daemon = Daemon::new();
    for body in [&b""[..], b"{", b"[]", br#"{"deviceId":"iPhone"}"#, br#"{"deviceId":1,"clientKind":"test"}"#] {
        let refused = daemon.serve_bytes("getScreenInfo", body.to_vec()).await;
        assert_eq!(refused, Err(OperationFailure::RequestMismatch), "{}", String::from_utf8_lossy(body));
    }
    assert!(daemon.table.operation_ids().all(|operation| operation != "shutdownDaemon"));
}

#[tokio::test]
async fn a_device_is_turned_off_and_on_by_name() {
    let daemon = Daemon::new();
    let device = json!({ "deviceId": "iPhone" });
    let stopped = daemon.json("stopDevice", &device).await;
    assert_eq!(stopped["alreadyStopped"], false);
    assert_eq!(stopped["device"]["deviceId"], DEVICE);
    assert_eq!(daemon.json("stopDevice", &device).await["alreadyStopped"], true);
    let not_ready = daemon.refusal("getScreenInfo", &client(json!({}))).await;
    assert_eq!(not_ready.code, TrailErrorCode::DeviceNotReady);
    assert_eq!(daemon.json("startDevice", &device).await["alreadyStarted"], false);
    assert_eq!(daemon.json("getScreenInfo", &client(json!({}))).await["deviceId"], DEVICE);
    daemon.application.begin_shutdown().await;
}

#[tokio::test]
async fn deep_links_are_saved_listed_and_deleted() {
    let daemon = Daemon::new();
    let link = json!({ "applicationId": APPLICATION, "name": "Home", "url": "exampleapp://home" });
    let saved = daemon.json("saveDeepLink", &link).await;
    let listed = daemon.json("listSavedDeepLinks", &json!({ "applicationId": APPLICATION })).await;
    assert_eq!(listed["links"], saved["links"]);
    assert_eq!(listed["links"][0]["url"], "exampleapp://home");

    let relative = json!({ "applicationId": APPLICATION, "name": "Home", "url": "/home" });
    let refused = daemon.refusal("saveDeepLink", &relative).await;
    assert_eq!(refused.message, "A saved Deep Link requires an absolute URL.");
    assert_eq!(refused.detail_value("field"), Some("url"));

    let gone = json!({ "applicationId": APPLICATION, "linkId": listed["links"][0]["id"] });
    assert_eq!(daemon.json("deleteSavedDeepLink", &gone).await["deleted"], true);
    assert_eq!(daemon.json("deleteSavedDeepLink", &gone).await["deleted"], false);
}

#[tokio::test]
async fn the_daemons_own_settings_change_one_field_at_a_time_and_say_what_is_kept() {
    let daemon = Daemon::new();
    let quit = daemon.json("getQuitSettings", &json!({})).await;
    assert_eq!((&quit["keepInMenuBar"], &quit["devicesOnQuit"]), (&json!(true), &json!("ask")));
    let quit = daemon.json("changeQuitSettings", &json!({ "devicesOnQuit": "keepRunning" })).await;
    assert_eq!((&quit["keepInMenuBar"], &quit["devicesOnQuit"]), (&json!(true), &json!("keepRunning")));
    assert_eq!(daemon.json("getQuitSettings", &json!({})).await["devicesOnQuit"], "keepRunning");
    let refused = daemon.refusal("changeQuitSettings", &json!({})).await;
    assert_eq!(refused.message, "A quit settings change needs keepInMenuBar or devicesOnQuit.");
    // An array is not a body with every field left out.
    assert_eq!(daemon.serve_bytes("changeQuitSettings", b"[]".to_vec()).await, Err(OperationFailure::RequestMismatch));

    let capture = daemon.json("changeCaptureSettings", &json!({ "soundReminderSuppressed": true })).await;
    assert_eq!((&capture["recordsDeviceSound"], &capture["soundReminderSuppressed"]), (&json!(false), &json!(true)));
    assert_eq!(capture["systemAudioPermission"], "notDetermined");
    assert_eq!(daemon.json("getCaptureSettings", &json!({})).await["soundReminderSuppressed"], true);

    assert_eq!(daemon.json("getToolsets", &json!({})).await["enabled"], json!(["basic"]));
    let toolsets = daemon.json("setToolsets", &json!({ "enabled": ["network", "device"] })).await;
    assert_eq!(toolsets["enabled"], json!(["basic", "device", "network"]));
    let refused = daemon.refusal("setToolsets", &json!({ "enabled": ["unknown"] })).await;
    assert_eq!(refused.message, "Unknown toolset 'unknown'.");
    assert_eq!(daemon.json("getToolsets", &json!({})).await["enabled"], json!(["basic", "device", "network"]));
}
