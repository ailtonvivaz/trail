//! Starting, stopping, restarting and using a device, restarting the adb server and reading the
//! application context.

use crate::support;

use serde_json::{Value, json};
use support::{FakeDaemon, Raw, failure, metadata};
use trail_api::ProtocolVersion;
use trail_client::TrailClientErrorCode as Code;
use trail_client_models::{
    ApplicationPresence, DeviceObservedState, DeviceUsageClient, DeviceUsageState, ResponseMetadata,
};

const DEVICE: &str = "ios-simulator:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee";
const PHYSICAL: &str = "ios-device:00008150-001A2B3C4D5E6F70";

fn descriptor(state: &str, readiness: &str, boot: Option<&str>) -> Value {
    let mut device = json!({
        "deviceId": DEVICE,
        "reference": "a1b2c3d4",
        "platform": "ios",
        "environment": "simulator",
        "name": "iPhone Test",
        "runtime": "iOS Test",
        "observedState": state,
        "sessionReadiness": readiness,
        "observedMonotonicNanoseconds": 43,
    });
    if let Some(boot) = boot {
        device["bootIdentity"] = json!(boot);
    }
    device
}

async fn answering(answer: Value) -> FakeDaemon {
    FakeDaemon::start(move |_, _| (200, answer.clone())).await
}

fn assert_current_protocol(daemon: &FakeDaemon) {
    let version = ProtocolVersion::CURRENT.to_string();
    assert_eq!(daemon.requests()[0].header("X-Trail-Protocol-Version"), Some(version.as_str()));
}

fn assert_current_metadata(answered: &ResponseMetadata) {
    assert_eq!(
        serde_json::to_value(answered.protocol_version).unwrap(),
        serde_json::to_value(ProtocolVersion::CURRENT).unwrap()
    );
}

#[tokio::test]
async fn device_restart_sends_the_current_protocol_and_maps_the_restarted_descriptor() {
    let daemon = answering(json!({
        "device": descriptor("started", "ready", Some("new-boot")),
        "wasStopped": false,
        "metadata": metadata(),
    }))
    .await;
    let (client, _) = daemon.client();

    let receipt = client.restart_device(DEVICE).await.unwrap();

    assert_current_protocol(&daemon);
    assert_eq!(daemon.last_body(), json!({ "deviceId": DEVICE }));
    assert_eq!(receipt.device.device_id, DEVICE);
    assert_eq!(receipt.device.observed_state, DeviceObservedState::Started);
    assert_eq!(receipt.device.boot_identity.as_deref(), Some("new-boot"));
    assert!(!receipt.was_stopped);
    assert_current_metadata(&receipt.metadata);
}

#[tokio::test]
async fn device_start_sends_the_protocol_and_maps_the_refreshed_descriptor() {
    let daemon = answering(json!({
        "device": descriptor("started", "ready", Some("boot-started")),
        "alreadyStarted": false,
        "metadata": metadata(),
    }))
    .await;
    let (client, _) = daemon.client();

    let receipt = client.start_device(DEVICE, true).await.unwrap();

    assert_current_protocol(&daemon);
    assert_eq!(daemon.last_body(), json!({ "deviceId": DEVICE, "coldBoot": true }));
    assert_eq!(receipt.device.device_id, DEVICE);
    assert_eq!(receipt.device.observed_state, DeviceObservedState::Started);
    assert!(!receipt.already_started);
    assert_current_metadata(&receipt.metadata);
}

#[tokio::test]
async fn device_stop_sends_the_protocol_and_maps_the_confirmed_descriptor() {
    let daemon = answering(json!({
        "device": descriptor("stopped", "notProbed", None),
        "alreadyStopped": false,
        "metadata": metadata(),
    }))
    .await;
    let (client, _) = daemon.client();

    let receipt = client.stop_device(DEVICE).await.unwrap();

    assert_current_protocol(&daemon);
    assert_eq!(daemon.last_body(), json!({ "deviceId": DEVICE }));
    assert_eq!(receipt.device.device_id, DEVICE);
    assert_eq!(receipt.device.observed_state, DeviceObservedState::Stopped);
    assert!(!receipt.already_stopped);
    assert_current_metadata(&receipt.metadata);
}

#[tokio::test]
async fn use_device_sends_the_device_and_maps_the_usage_failure_code_and_clients() {
    let daemon = answering(json!({
        "deviceId": PHYSICAL,
        "usage": {
            "state": "failed",
            "requested": true,
            "activeOperations": 2,
            "failureCode": "device_not_ready",
            "clients": [{ "kind": "cli", "instanceId": "cli-1", "name": "trail", "active": false }],
        },
        "metadata": metadata(),
    }))
    .await;
    let (client, _) = daemon.client();

    let receipt = client.use_device(PHYSICAL).await.unwrap();

    assert_current_protocol(&daemon);
    assert_eq!(daemon.last_body(), json!({ "deviceId": PHYSICAL }));
    assert_eq!(receipt.device_id, PHYSICAL);
    assert_eq!(receipt.usage.state, DeviceUsageState::Failed);
    assert!(receipt.usage.requested);
    assert_eq!(receipt.usage.active_operations, 2);
    assert_eq!(receipt.usage.failure_code.as_deref(), Some("device_not_ready"));
    assert_eq!(
        receipt.usage.clients,
        [DeviceUsageClient {
            kind: "cli".to_owned(),
            instance_id: "cli-1".to_owned(),
            name: Some("trail".to_owned()),
            active: false,
        }]
    );
    assert!(!receipt.usage.has_agent_or_cli_client());
    assert_current_metadata(&receipt.metadata);
}

#[tokio::test]
async fn release_device_maps_released_to_the_receipt() {
    let daemon = answering(json!({ "deviceId": PHYSICAL, "released": true, "metadata": metadata() })).await;
    let (client, _) = daemon.client();

    let receipt = client.release_device(PHYSICAL).await.unwrap();

    assert_eq!(daemon.last_body(), json!({ "deviceId": PHYSICAL }));
    assert_eq!(receipt.device_id, PHYSICAL);
    assert!(receipt.released);
}

#[tokio::test]
async fn a_daemon_error_on_use_device_surfaces_with_its_code() {
    let daemon = FakeDaemon::start(|_, _| (409, failure("device_in_use", "In use."))).await;
    let (client, _) = daemon.client();

    let error = client.use_device(PHYSICAL).await.unwrap_err();

    assert_eq!(error.code, Code::DeviceInUse);
}

async fn answering_no_content(protocol: String) -> FakeDaemon {
    FakeDaemon::start_raw(move |_, _| {
        Some(Raw { status: 204, headers: vec![("X-Trail-Protocol-Version", protocol.clone())], body: Vec::new() })
    })
    .await
}

#[tokio::test]
async fn restarting_adb_sends_one_empty_request_at_the_current_protocol_and_completes_on_204() {
    let daemon = answering_no_content(ProtocolVersion::CURRENT.to_string()).await;
    let (client, _) = daemon.client();

    client.restart_adb_server().await.unwrap();

    assert_eq!(daemon.requests().len(), 1);
    assert_current_protocol(&daemon);
}

#[tokio::test]
async fn an_adb_restart_answered_in_another_protocol_is_a_protocol_mismatch() {
    assert_ne!(ProtocolVersion::CURRENT.to_string(), "0.2");
    let daemon = answering_no_content("0.2".to_owned()).await;
    let (client, _) = daemon.client();

    let error = client.restart_adb_server().await.unwrap_err();

    assert_eq!(error.code, Code::ProtocolMismatch);
    assert_eq!(error.message, "The daemon selected an incompatible protocol version.");
    let details: Vec<(&str, &str)> =
        error.details.iter().map(|detail| (detail.key.as_str(), detail.value.as_str())).collect();
    let requested = ProtocolVersion::CURRENT.to_string();
    assert_eq!(details, [("requested", requested.as_str()), ("received", "0.2")]);
}

#[tokio::test]
async fn a_device_selector_resolves_to_the_canonical_application_context_identity() {
    let resolved = "ios-simulator:7639d677-0000-4000-8000-000000000001";
    let daemon = answering(json!({
        "deviceId": resolved,
        "sessionId": "session-application-context",
        "sessionGeneration": 3,
        "surface": "application",
        "surfaceApplicationId": "com.example.Left",
        "visibleApplicationIds": ["com.example.Left", "com.example.Right"],
        "selectedApplicationId": "com.example.Right",
        "applicationPresence": {
            "targetApplicationId": "com.example.Right",
            "presence": "visible",
            "observedSurface": "application",
            "observedApplicationId": "com.example.Left",
            "origin": "observed",
            "revision": { "generation": 3, "sequence": 7 },
            "observedAtMonotonicNanoseconds": 42,
            "relaunched": false,
        },
        "observationGeneration": 3,
        "observationSequence": 7,
        "observedAtMonotonicNanoseconds": 42,
        "health": "healthy",
        "metrics": { "eventCount": 1, "pullCount": 2, "recoveryCount": 0, "ignoredObservationCount": 0 },
        "metadata": metadata(),
    }))
    .await;
    let (mut client, _) = daemon.client();
    client.client_instance_id = "cli-application-context-selector".to_owned();

    let context = client.application_context("7639d677").await.unwrap();

    assert_eq!(context.device_id, resolved);
    assert_eq!(
        context.visible_application_ids,
        Some(vec!["com.example.Left".to_owned(), "com.example.Right".to_owned()])
    );
    assert_eq!(context.application_presence.map(|presence| presence.presence), Some(ApplicationPresence::Visible));
    assert_eq!(daemon.last_body()["deviceId"], json!("7639d677"));
}
