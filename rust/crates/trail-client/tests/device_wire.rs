//! Known devices, screen info and the Desktop parity operations.

use crate::support;

use serde_json::{Value, json};
use support::{FakeDaemon, Raw, failure, metadata};
use trail_api::{ClientKind, ProtocolVersion};
use trail_client::{TrailClient, TrailClientError, TrailClientErrorCode as Code, TrailClientResult, mapped};
use trail_client_models::{
    DeviceDisplayState, DeviceList, DevicePresence, DeviceTransport, LocationCoordinates, LocationTripDestination,
    NetworkBodyDescription, NetworkBodyReadResult, NetworkBodyReference, SavedLocationPlace, ScreenOrientation,
    Timestamp,
};

const DEVICE: &str = "ios-simulator:11111111-2222-3333-4444-555555555555";
const PHYSICAL: &str = "ios-device:00008150-001A2B3C4D5E6F70";

fn device(id: &str, environment: &str, name: &str, state: &str) -> Value {
    json!({
        "deviceId": id,
        "reference": "e5f6a7b8",
        "platform": "ios",
        "environment": environment,
        "name": name,
        "runtime": "iOS 27.0",
        "observedState": state,
        "sessionReadiness": "ready",
        "observedMonotonicNanoseconds": 1,
    })
}

fn device_list(devices: Vec<Value>) -> DeviceList {
    let answer: trail_api::DeviceListResponse =
        serde_json::from_value(json!({ "devices": devices, "diagnostics": [], "metadata": metadata() })).unwrap();
    mapped(answer).unwrap()
}

#[test]
fn a_disconnected_physical_device_maps_with_its_presence_memory_and_display_state() {
    let mut phone = device(PHYSICAL, "physical", "Test iPhone", "unavailable");
    phone["sessionReadiness"] = json!("notProbed");
    phone["diagnostic"] = json!({ "code": "device_disconnected", "message": "The device is no longer connected." });
    phone["presence"] = json!("disconnected");
    phone["known"] = json!(true);
    phone["lastSeenMilliseconds"] = json!(1_795_400_000_000_i64);
    phone["lastTransport"] = json!("network");
    phone["displayState"] = json!("disconnected");
    let mut simulator = device(DEVICE, "simulator", "Test Sim", "started");
    simulator["known"] = json!(true);
    simulator["displayState"] = json!("on");

    let list = device_list(vec![phone, simulator]);

    let phone = &list.devices[0];
    assert_eq!(phone.presence, Some(DevicePresence::Disconnected));
    assert_eq!(phone.physical_connection, None);
    assert!(phone.is_known);
    assert_eq!(phone.last_seen_milliseconds, Some(1_795_400_000_000));
    assert_eq!(phone.last_transport, Some(DeviceTransport::Network));
    assert_eq!(phone.display_state, Some(DeviceDisplayState::Disconnected));
    assert_eq!(list.devices[1].presence, None);
    assert_eq!(list.devices[1].display_state, Some(DeviceDisplayState::On));
}

#[test]
fn a_device_without_the_known_device_fields_reads_them_as_absent() {
    let list = device_list(vec![device(DEVICE, "simulator", "Test Sim", "started")]);
    let device = &list.devices[0];
    assert_eq!(device.display_state, None);
    assert_eq!(device.presence, None);
    assert!(!device.is_known);
}

#[test]
fn the_model_name_maps_and_the_shown_model_falls_back_to_the_identifier_never_the_device_name() {
    const MODEL: &str = "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro";
    let named = |id: &str, hardware: Option<&str>, model: Option<&str>| {
        let mut device = device(&format!("ios-simulator:{id}"), "simulator", "My test phone", "started");
        if let Some(hardware) = hardware {
            device["hardwareModel"] = json!(hardware);
        }
        if let Some(model) = model {
            device["modelName"] = json!(model);
        }
        device
    };

    let list = device_list(vec![
        named("a", Some(MODEL), Some("iPhone 17 Pro")),
        named("b", Some(MODEL), None),
        named("c", None, None),
    ]);

    let names: Vec<Option<&str>> = list.devices.iter().map(|device| device.model_name.as_deref()).collect();
    assert_eq!(names, [Some("iPhone 17 Pro"), None, None]);
    let shown: Vec<Option<&str>> = list.devices.iter().map(|device| device.shown_model()).collect();
    assert_eq!(shown, [Some("iPhone 17 Pro"), Some(MODEL), None]);
}

/// Echoes the device a forget or a deletion named.
async fn forgetting() -> FakeDaemon {
    FakeDaemon::start(|_, body| (200, json!({ "deviceId": body["deviceId"], "metadata": metadata() }))).await
}

fn assert_current_protocol(daemon: &FakeDaemon) {
    let version = ProtocolVersion::CURRENT.to_string();
    assert_eq!(daemon.requests()[0].header("X-Trail-Protocol-Version"), Some(version.as_str()));
}

#[tokio::test]
async fn forget_sends_the_current_protocol_and_maps_the_receipt() {
    let daemon = forgetting().await;
    let (client, _) = daemon.client();

    let receipt = client.forget_device(PHYSICAL).await.unwrap();

    assert_current_protocol(&daemon);
    assert_eq!(daemon.last_body(), json!({ "deviceId": PHYSICAL }));
    assert_eq!(receipt.device_id, PHYSICAL);
}

#[tokio::test]
async fn delete_sends_the_current_protocol_and_maps_the_receipt() {
    let daemon = forgetting().await;
    let (client, _) = daemon.client();

    let receipt = client.delete_device("ios-simulator:SIM-0001").await.unwrap();

    assert_current_protocol(&daemon);
    assert_eq!(daemon.last_body(), json!({ "deviceId": "ios-simulator:SIM-0001" }));
    assert_eq!(receipt.device_id, "ios-simulator:SIM-0001");
}

#[tokio::test]
async fn device_in_use_by_this_trail_crosses_the_wire_unchanged() {
    let daemon = FakeDaemon::start(|_, _| (409, failure("device_in_use_by_this_trail", "In use."))).await;
    let (client, _) = daemon.client();

    let error = client.forget_device(PHYSICAL).await.unwrap_err();

    assert_eq!(error.code, Code::DeviceInUseByThisTrail);
}

#[tokio::test]
async fn screen_info_sends_the_client_identity_and_maps_generation_and_geometry() {
    let daemon = FakeDaemon::start(|_, _| {
        (
            200,
            json!({
                "deviceId": DEVICE,
                "geometry": {
                    "viewportInScreenPoints": { "x": 0, "y": 0, "width": 390, "height": 844 },
                    "pixelSize": { "width": 1170, "height": 2532 },
                    "scale": 3,
                    "orientation": "portrait",
                },
                "sessionId": "session-output",
                "generation": 7,
                "capturedAtMonotonicNanoseconds": 42,
                "metadata": metadata(),
            }),
        )
    })
    .await;
    let (mut client, _) = daemon.client();
    client.client_instance_id = "cli-01".to_owned();

    let screen = client.screen_info(DEVICE).await.unwrap();

    assert_eq!(screen.generation, 7);
    assert_eq!(screen.geometry.orientation, ScreenOrientation::Portrait);
    assert_current_protocol(&daemon);
    assert_eq!(daemon.last_body(), json!({ "deviceId": DEVICE, "clientKind": "cli", "clientInstanceId": "cli-01" }));
}

/// A client of a daemon that must never be reached.
async fn parity_client(instance: &str) -> (FakeDaemon, TrailClient, std::sync::Arc<support::Lifecycle>) {
    let daemon = FakeDaemon::start(|_, _| (500, failure("internal", "Unexpected request."))).await;
    let (mut client, lifecycle) = daemon.client();
    client.client_kind = ClientKind::Test;
    client.client_instance_id = instance.to_owned();
    (daemon, client, lifecycle)
}

fn assert_refused<T>(result: TrailClientResult<T>, field: &str) {
    let Err(TrailClientError { code, details, .. }) = result else {
        panic!("expected an invalid argument for {field}")
    };
    assert_eq!(code, Code::InvalidArgument, "{field}");
    assert!(details.iter().any(|detail| detail.key == "field" && detail.value == field), "{field}: {details:?}");
}

#[tokio::test]
async fn a_device_operation_without_a_client_identity_fails_before_the_daemon_is_discovered() {
    let (_daemon, client, lifecycle) = parity_client("").await;
    assert_refused(client.current_location(DEVICE).await, "clientInstanceId");
    assert_eq!(lifecycle.calls(), Vec::<&str>::new());
}

#[tokio::test]
async fn a_location_place_updated_before_it_was_created_fails_before_the_daemon_is_discovered() {
    let (_daemon, client, lifecycle) = parity_client("test-desktop-parity").await;
    let place = SavedLocationPlace {
        id: uuid::Uuid::new_v4(),
        name: "São Paulo".to_owned(),
        detail: None,
        coordinates: LocationCoordinates::new(-23.5505, -46.6333).unwrap(),
        place_id: None,
        pinned: false,
        last_used_at: Timestamp::from_unix_seconds(10).unwrap(),
        created_at: Timestamp::from_unix_seconds(20).unwrap(),
        updated_at: Timestamp::from_unix_seconds(10).unwrap(),
    };
    assert_refused(client.upsert_location_place(&place).await, "updatedAt");
    assert_eq!(lifecycle.calls(), Vec::<&str>::new());
}

#[tokio::test]
async fn a_location_trip_validates_its_device_destination_and_the_mode_of_its_action() {
    let (_daemon, client, lifecycle) = parity_client("test-desktop-parity").await;
    assert_refused(client.open_location_trip_observation(" invalid-device").await, "deviceId");
    let blank = LocationTripDestination::Query("  ".to_owned());
    let started = client.start_location_trip(DEVICE, &blank, trail_api::LocationTravelMode::Car).await;
    assert_refused(started, "destination.query");
    let configure = trail_api::LocationTripControlAction::Configure;
    assert_refused(client.control_location_trip(DEVICE, configure, None).await, "mode");
    assert_eq!(lifecycle.calls(), Vec::<&str>::new());
}

#[tokio::test]
async fn network_rich_operations_refuse_an_invalid_capture_identity_and_backfill_limit() {
    let (_daemon, client, lifecycle) = parity_client("test-desktop-parity").await;
    assert_refused(client.export_network_har(" capture-one").await, "trafficId");
    assert_refused(client.read_network_event_backfill("capture-one", 0).await, "limit");
    assert_eq!(lifecycle.calls(), Vec::<&str>::new());
}

#[tokio::test]
async fn a_har_export_is_the_document_the_daemon_sends_as_a_json_string() {
    let document = r#"{"log":{"version":"1.2","entries":[]}}"#;
    let daemon = FakeDaemon::start_raw(move |_, _| {
        let mut answer = Raw::json(200, &json!(document));
        answer.headers = vec![("X-Trail-Traffic-ID", "traffic-one".to_owned())];
        Some(answer)
    })
    .await;
    let (client, _lifecycle) = daemon.client();
    let export = client.export_network_har("traffic-one").await.unwrap();
    assert_eq!(String::from_utf8(export.data).unwrap(), document);
}

#[test]
fn a_network_body_read_keeps_the_bytes_its_reference_names() {
    let data = b"body".to_vec();
    let description = NetworkBodyDescription {
        media_type: Some("text/plain".to_owned()),
        charset: Some("utf-8".to_owned()),
        ..NetworkBodyDescription::default()
    };
    let reference = NetworkBodyReference::new(
        "230d8358dc8e8890b4c58deeb62912ee2f20357ae92a5cc861b98e68fe31acb5",
        4,
        4,
        description,
        false,
    )
    .unwrap();
    let version = serde_json::from_value(serde_json::to_value(ProtocolVersion::CURRENT).unwrap()).unwrap();

    let result = NetworkBodyReadResult::new("capture-one", reference, data.clone(), version).unwrap();

    assert_eq!(result.data, data);
}

#[test]
fn desktop_links_carry_the_attempt_id_and_encode_a_device_id_with_reserved_characters() {
    use trail_client::TrailDesktopLink;
    assert_eq!(TrailDesktopLink::pairing("01JABCDEF"), "trail://pairing?id=01JABCDEF");
    assert_eq!(TrailDesktopLink::device("android-device:MOTO G54"), "trail://device?id=android-device:MOTO%20G54");
}
