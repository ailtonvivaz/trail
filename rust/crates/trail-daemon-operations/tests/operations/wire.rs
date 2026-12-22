//! What the REST operations answer around holds, restarts, selectors and Sessions.

use std::collections::HashMap;
use std::sync::Arc;

use serde_json::{Value, json};
use trail_api::ProtocolVersion;
use trail_base::{DeviceId, DeviceNamespace, TrailErrorCode};
use trail_daemon_application::{DaemonApplication, DaemonApplicationConfiguration};
use trail_daemon_operations::{OperationBody, OperationFailure, OperationRequest, OperationServices, OperationTable};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_daemon_services::{SessionHoldController, SessionHoldReleaseReason};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState, DeviceTransport, InMemoryKnownDeviceStore,
    PhysicalDeviceConnection,
};
use trail_runtime::{SessionClientKind, SessionOwnerRequest};
use trail_session::testing::{FakeIdGenerator, FakeSessionAdapter, FakeSessionStage};

use crate::support::{CORRELATION, DEVICE, Daemon, client};

async fn hold(daemon: &Daemon) -> Arc<SessionHoldController> {
    let owner =
        SessionOwnerRequest::new(SessionClientKind::Test, "operations-hold", "hold", "corr-hold", None).unwrap();
    daemon.application.open_session_hold("operations-hold", &DeviceId::parse(DEVICE).unwrap(), &owner).await.unwrap()
}

fn sequence(daemon: &Daemon, stage: FakeSessionStage) -> u64 {
    let events = daemon.adapter.recorded_events();
    events.iter().find(|event| event.stage == stage).expect("the stage ran").sequence
}

#[tokio::test]
async fn a_device_stop_invalidates_the_active_hold_before_the_provider_shuts_down() {
    let daemon = Daemon::new();
    let hold = hold(&daemon).await;

    let answer = daemon.json("stopDevice", &json!({ "deviceId": DEVICE })).await;

    assert_eq!(answer["device"]["observedState"], "stopped");
    assert_eq!(answer["alreadyStopped"], false);
    let release = hold.close(SessionHoldReleaseReason::ClientRequest).await;
    assert_eq!(release.reason, SessionHoldReleaseReason::Invalidated);
    assert!(sequence(&daemon, FakeSessionStage::ShutdownComplete) < sequence(&daemon, FakeSessionStage::Stop));
    assert!(daemon.application.session_snapshots().unwrap().is_empty());
}

#[tokio::test]
async fn a_stopped_device_is_still_named_by_its_human_selector() {
    let daemon = Daemon::new();

    let stopped = daemon.json("stopDevice", &json!({ "deviceId": "iPhone" })).await;
    assert_eq!(stopped["device"]["deviceId"], DEVICE);
    assert_eq!(stopped["device"]["observedState"], "stopped");

    let started = daemon.json("startDevice", &json!({ "deviceId": "iPhone" })).await;
    assert_eq!(started["device"]["deviceId"], DEVICE);
    assert_eq!(started["alreadyStarted"], false);
}

#[tokio::test]
async fn a_device_restart_invalidates_the_active_hold_before_the_provider_restarts() {
    let daemon = Daemon::new();
    let hold = hold(&daemon).await;

    let answer = daemon.json("restartDevice", &json!({ "deviceId": "iPhone" })).await;

    assert_eq!(answer["device"]["deviceId"], DEVICE);
    assert_eq!(answer["device"]["observedState"], "started");
    assert_eq!(answer["wasStopped"], false);
    let release = hold.close(SessionHoldReleaseReason::ClientRequest).await;
    assert_eq!(release.reason, SessionHoldReleaseReason::Invalidated);
    let stop = sequence(&daemon, FakeSessionStage::Stop);
    assert!(sequence(&daemon, FakeSessionStage::ShutdownComplete) < stop);
    assert!(stop < sequence(&daemon, FakeSessionStage::Start));
    assert!(daemon.application.session_snapshots().unwrap().is_empty());
}

#[tokio::test]
async fn a_device_that_restarts_inside_its_session_keeps_the_hold_through_the_reboot() {
    let daemon = Daemon::new();
    daemon.adapter.set_restarts_in_session(true);
    let hold = hold(&daemon).await;
    let before = daemon.application.session_snapshots().unwrap().remove(0);

    daemon.json("restartDevice", &json!({ "deviceId": "iPhone" })).await;

    let after = daemon.application.session_snapshots().unwrap().remove(0);
    assert_eq!(after.session_id, before.session_id);
    assert_eq!(after.generation, before.generation);
    assert_eq!(daemon.adapter.in_session_restarts(), std::slice::from_ref(&before.session_id));
    let release = hold.close(SessionHoldReleaseReason::ClientRequest).await;
    assert_eq!(release.reason, SessionHoldReleaseReason::ClientRequest);
}

#[tokio::test]
async fn crash_history_is_filtered_by_the_canonical_id_of_a_disconnected_device() {
    let daemon = Daemon::new();
    let answer =
        daemon.json("listCrashes", &json!({ "deviceId": "@session:mcp-reader:ios-simulator:disconnected" })).await;
    assert_eq!(answer["crashes"], json!([]));
}

#[tokio::test]
async fn an_application_request_resolves_a_device_name_before_the_session_refuses_it() {
    let daemon = Daemon::new();
    let refused = daemon.refusal("listApplications", &client(json!({ "deviceId": "iPhone" }))).await;
    assert_eq!(refused.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(daemon.count(FakeSessionStage::Create), 1);
    let sessions = daemon.application.session_snapshots().unwrap();
    assert_eq!(sessions.len(), 1);
    assert_eq!(sessions[0].device_id.as_str(), DEVICE);
    assert_eq!(sessions[0].refcount, 0);
}

#[tokio::test]
async fn readiness_probe_protected_screen_and_sessions_map_the_domain() {
    let daemon = Daemon::new();

    let readiness = daemon.json("getHostReadiness", &Value::Null).await;
    assert_eq!(readiness["canUseTrail"], true);
    let probes = readiness["probes"].as_array().unwrap();
    assert_eq!(probes.len(), 1);
    assert_eq!(probes[0]["adapterId"], "fake-ios-simulator");
    assert_eq!(probes[0]["platform"], "ios");
    assert_eq!(probes[0]["status"], "ready");
    assert_eq!(probes[0]["availableDeviceCount"], 1);
    assert!(daemon.application.session_snapshots().unwrap().is_empty());

    let probe = daemon.json("probeSession", &client(json!({}))).await;
    assert_eq!(probe["released"], true);
    assert_eq!(probe["session"]["refcount"], 1);
    assert_eq!(probe["session"]["owners"][0]["operation"], "session.probe");
    assert_eq!(probe["session"]["owners"][0]["correlationId"], CORRELATION);
    assert!(probe["roundTripMilliseconds"].as_f64().unwrap() >= 0.0);
    assert_eq!(probe.get("deviceLock"), None);

    let protected = daemon.json("getProtectedScreen", &client(json!({}))).await;
    assert_eq!(protected["deviceId"], DEVICE);
    assert_eq!(protected.get("protectedScreen"), None);
    assert!(protected["generation"].as_u64().unwrap() >= 1);
    assert_eq!(protected["captureShowsProtectedScreens"], true);

    let sessions = daemon.json("listSessions", &Value::Null).await;
    assert_eq!(sessions["sessions"].as_array().unwrap().len(), 1);
    assert_eq!(sessions["sessions"][0]["refcount"], 0);
    assert_eq!(sessions["sessions"][0]["owners"], json!([]));
}

#[tokio::test]
async fn the_forget_route_forgets_a_disconnected_device_and_answers_its_id() {
    let phone_id = DeviceId::new(DeviceNamespace::IosDevice, "iphone-1").unwrap();
    let mut init =
        DeviceDescriptorInit::new(phone_id.clone(), "Test iPhone", "iOS 27.1", DeviceObservedState::Started, 1);
    init.boot_identity = Some("boot-iphone-1".to_owned());
    let connection =
        PhysicalDeviceConnection::new([DeviceTransport::Usb], DeviceTransport::Usb, "iPhone18,1", None, None);
    init.physical_connection = Some(connection.unwrap());
    let phones = Arc::new(FakeSessionAdapter::with_fixtures(
        "fake-ios-device",
        DeviceNamespace::IosDevice,
        vec![DeviceDescriptor::new(init).unwrap()],
        None,
        None,
        None,
    ));
    let mut configuration = DaemonRuntimeServiceConfiguration::new("daemon-forget", vec![phones.clone()]);
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    configuration.known_devices = Arc::new(InMemoryKnownDeviceStore::default());
    let runtime = DaemonRuntimeService::new(configuration).unwrap();
    let directory = tempfile::tempdir().unwrap();
    let application = DaemonApplication::new(DaemonApplicationConfiguration::new(
        runtime,
        directory.path().join("data"),
        directory.path().join("cache"),
    ));
    let table = OperationTable::new(OperationServices { application: application.clone(), remote_access: None });
    let forget = || {
        let request = OperationRequest {
            path: HashMap::new(),
            query: HashMap::new(),
            body: json!({ "deviceId": phone_id.as_str() }).to_string().into_bytes(),
            correlation_id: CORRELATION.to_owned(),
            protocol_version: ProtocolVersion::CURRENT,
            client_name: None,
            through_remote: false,
        };
        table.serve("forgetDevice", request).expect("the daemon serves this operation")
    };
    application.discover_devices().await.unwrap();
    phones.set_devices(Vec::new());
    application.discover_devices().await.unwrap();

    let forgotten = forget().await.unwrap();
    let OperationBody::Json(body) = forgotten.body else { panic!("expected a JSON body") };
    assert_eq!(body["deviceId"], phone_id.as_str());
    let listed = application.discover_devices().await.unwrap();
    assert!(!listed.devices.iter().any(|device| device.device_id == phone_id));

    match forget().await {
        Err(OperationFailure::Trail(error)) => assert_eq!(error.code, TrailErrorCode::DeviceNotFound),
        other => panic!("expected device_not_found, got {other:?}"),
    }
}

#[tokio::test]
async fn physical_device_preferences_are_read_and_changed() {
    let daemon = Daemon::new();

    let initial = daemon.json("getPhysicalDevicePreferences", &json!({})).await;
    assert_eq!(initial["turnOnWirelessWhenPlugged"], false);

    let changed = daemon.json("setPhysicalDevicePreferences", &json!({ "turnOnWirelessWhenPlugged": true })).await;
    assert_eq!(changed["turnOnWirelessWhenPlugged"], true);
    assert!(daemon.application.session_snapshots().unwrap().is_empty());
}

#[tokio::test]
async fn restarting_the_adb_server_needs_an_adapter_that_owns_one() {
    let daemon = Daemon::new();

    let refused =
        trail_runtime::SessionCallConfirmation::scope(true, daemon.refusal("restartADBServer", &json!({}))).await;

    assert_eq!(refused.code, TrailErrorCode::CapabilityUnavailable);
}

#[tokio::test]
async fn without_the_persons_confirmation_the_adb_restart_is_refused_and_names_the_effect() {
    let daemon = Daemon::new();

    let refused = daemon.refusal("restartADBServer", &json!({})).await;

    assert_eq!(refused.code, TrailErrorCode::ConfirmationRequired);
    assert_eq!(refused.detail_value("effect"), Some("adb.server.restart"));
}

#[tokio::test]
async fn a_device_whose_provider_has_no_accessibility_service_to_restart_answers_capability_unavailable() {
    let daemon = Daemon::new();

    let refused = daemon.refusal("restartAccessibilityService", &client(json!({}))).await;

    assert_eq!(refused.code, TrailErrorCode::CapabilityUnavailable);
    daemon.application.begin_shutdown().await;
}
