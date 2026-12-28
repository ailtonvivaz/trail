//! The contract fixtures decode into the generated types and encode back to the same JSON.

use std::path::PathBuf;

use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};
use trail_api::*;

fn contracts() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../Contracts")
}

fn round_trip<T: DeserializeOwned + Serialize>(value: &Value) -> T {
    let decoded: T =
        serde_json::from_value(value.clone()).unwrap_or_else(|error| panic!("{}: {error}", std::any::type_name::<T>()));
    assert_eq!(&serde_json::to_value(&decoded).unwrap(), value);
    decoded
}

fn fixture<T: DeserializeOwned + Serialize>(name: &str) -> T {
    let text = std::fs::read_to_string(contracts().join("fixtures").join(name)).unwrap();
    round_trip(&serde_json::from_str(&text).unwrap())
}

macro_rules! fixtures {
    ($($(#[$attribute:meta])* $test:ident: $file:literal => $type:ty,)*) => {
        $(
            #[test]
            $(#[$attribute])*
            fn $test() {
                fixture::<$type>($file);
            }
        )*

        const COVERED: &[&str] = &[$($file),*];
    };
}

fixtures! {
    health_ready: "health.ready.json" => HealthResponse,
    #[ignore = "fixture predates schema: devices[].reference is required"]
    devices_mixed: "devices.mixed.json" => DeviceListResponse,
    error_device_ambiguous: "error.device-ambiguous.json" => ErrorEnvelope,
    error_protocol_mismatch: "error.protocol-mismatch.json" => ErrorEnvelope,
    #[ignore = "fixture predates schema: deviceId, projection, mutationSequence, semanticFingerprint and elements[].stableId are required"]
    perception_snapshot: "perception-snapshot.ready.json" => PerceptionSnapshotResponse,
    #[ignore = "fixture predates schema: deviceId is required"]
    screen_info: "screen-info.ready.json" => ScreenInfoResponse,
    session_probe_request: "session-probe.request.json" => SessionProbeRequest,
    session_probe_ready: "session-probe.ready.json" => SessionProbeResponse,
    ws_acquire: "ws.acquire.json" => SessionHoldAcquire,
    ws_release: "ws.release.json" => SessionHoldRelease,
    ws_session_acquired: "ws.session-acquired.json" => SessionAcquiredEvent,
    ws_session_released: "ws.session-released.json" => SessionReleasedEvent,
    ws_error: "ws.error.json" => SessionErrorEvent,
}

/// The ignored fixtures only lack required properties: with those filled in, everything they do
/// carry round-trips.
#[test]
fn incomplete_fixtures_round_trip_once_completed() {
    let load = |name: &str| -> Value {
        let text = std::fs::read_to_string(contracts().join("fixtures").join(name)).unwrap();
        serde_json::from_str(&text).unwrap()
    };

    let mut devices = load("devices.mixed.json");
    for device in devices["devices"].as_array_mut().unwrap() {
        device["reference"] = json!("phone");
    }
    round_trip::<DeviceListResponse>(&devices);

    let mut screen = load("screen-info.ready.json");
    screen["deviceId"] = json!("ios-simulator:1");
    round_trip::<ScreenInfoResponse>(&screen);

    let mut snapshot = load("perception-snapshot.ready.json");
    snapshot["deviceId"] = json!("ios-simulator:1");
    snapshot["projection"] = json!("canonical");
    snapshot["mutationSequence"] = json!(1);
    snapshot["semanticFingerprint"] = json!("fingerprint");
    for element in snapshot["elements"].as_array_mut().unwrap() {
        element["stableId"] = json!("stable");
    }
    round_trip::<PerceptionSnapshotResponse>(&snapshot);
}

/// Fixtures that are not instances of a contract schema: the registry file has its own JSON
/// Schema, and the screenshot one lists the HTTP headers of an image response.
const NOT_SCHEMAS: &[&str] = &["daemon-registry.ready.json", "screenshot.metadata.json"];

#[test]
fn every_fixture_is_accounted_for() {
    for entry in std::fs::read_dir(contracts().join("fixtures")).unwrap() {
        let entry = entry.unwrap();
        let name = entry.file_name().into_string().unwrap();
        if entry.file_type().unwrap().is_file() && name.ends_with(".json") {
            assert!(COVERED.contains(&name.as_str()) || NOT_SCHEMAS.contains(&name.as_str()), "{name} has no test");
        }
    }
}

fn action(scope: &str, kind: &str) -> Value {
    json!({ "scope": scope, "kind": kind, "point": { "x": 0.25, "y": 1 } })
}

#[test]
fn input_action_takes_the_variant_its_constants_name() {
    // Tap and double tap have the same shape, so only `kind` tells them apart.
    assert!(matches!(round_trip(&action("physical", "tap")), InputAction::PhysicalTapAction(_)));
    assert!(matches!(round_trip(&action("physical", "doubleTap")), InputAction::PhysicalDoubleTapAction(_)));
    let element = json!({
        "scope": "element",
        "kind": "tap",
        "application": { "kind": "foreground" },
        "query": { "label": "Continue" },
    });
    assert!(matches!(round_trip(&element), InputAction::ElementTapAction(_)));
}

#[test]
fn input_action_rejects_unknown_constants_and_keys() {
    let unknown_kind = action("physical", "poke");
    assert!(serde_json::from_value::<InputAction>(unknown_kind).is_err());
    let mut extra = action("physical", "tap");
    extra["extra"] = json!(true);
    assert!(serde_json::from_value::<InputAction>(extra).is_err());
}

#[test]
fn process_counts_are_optional_and_only_total_threads_must_be_positive() {
    let text = std::fs::read_to_string(contracts().join("openapi.yaml")).unwrap();
    let document = yaml_rust2::YamlLoader::load_from_str(&text).unwrap();
    let schema = &document[0]["components"]["schemas"]["PerformanceProcessMetrics"];
    let required = schema["required"].as_vec();
    for (name, minimum) in [("threadCount", 1), ("runningThreadCount", 0), ("fileDescriptorCount", 0)] {
        let field = &schema["properties"][name];
        assert_eq!(field["type"].as_str(), Some("integer"), "{name}");
        assert_eq!(field["minimum"].as_i64(), Some(minimum), "{name}");
        assert!(!required.is_some_and(|keys| keys.iter().any(|key| key.as_str() == Some(name))), "{name}");
    }
    round_trip::<PerformanceProcessMetrics>(&json!({}));
    round_trip::<PerformanceProcessMetrics>(
        &json!({"threadCount": 1, "runningThreadCount": 0, "fileDescriptorCount": 0}),
    );
}

#[test]
fn a_scenario_start_may_ask_for_the_evidence_of_every_step() {
    let base = json!({
        "deviceId": "ios:one", "clientKind": "cli", "clientInstanceId": "one", "source": "name: A", "fileName": "a.trail",
        "env": {}
    });
    let without: ScenarioRunStartRequest = round_trip(&base);
    assert_eq!(without.evidence, None);
    for (text, mode) in [("failure", ScenarioEvidenceMode::Failure), ("all", ScenarioEvidenceMode::All)] {
        let mut request = base.clone();
        request["evidence"] = json!(text);
        assert_eq!(round_trip::<ScenarioRunStartRequest>(&request).evidence, Some(mode));
    }
    let mut unknown = base;
    unknown["evidence"] = json!("some");
    assert!(serde_json::from_value::<ScenarioRunStartRequest>(unknown).is_err());
}

#[test]
fn current_protocol_version_is_the_contract_version() {
    let text = std::fs::read_to_string(contracts().join("openapi.yaml")).unwrap();
    let document = yaml_rust2::YamlLoader::load_from_str(&text).unwrap();
    let version = document[0]["info"]["version"].as_str().unwrap();
    let (major_minor, _patch) = version.rsplit_once('.').unwrap();
    assert_eq!(major_minor.parse(), Ok(ProtocolVersion::CURRENT));
    assert_eq!(ProtocolVersion::CURRENT.to_string(), major_minor);

    let text = std::fs::read_to_string(contracts().join("websocket.yaml")).unwrap();
    let document = yaml_rust2::YamlLoader::load_from_str(&text).unwrap();
    assert_eq!(document[0]["info"]["version"].as_str(), Some(version));
    let policy = &document[0]["x-trail-upgrade-policy"];
    assert_eq!(policy["protocolVersion"].as_str(), Some(major_minor));
    let minimum = policy["remoteMinimumProtocolVersion"].as_str().unwrap();
    assert_eq!(minimum.parse(), Ok(ProtocolVersion::MINIMUM));
}

#[test]
fn protocol_version_text_is_two_unsigned_numbers() {
    for text in ["", "1", "1.", ".1", "1.2.3", "+1.2", "1.-2", "a.b", "65536.0"] {
        assert!(text.parse::<ProtocolVersion>().is_err(), "{text:?}");
    }
}

#[test]
fn error_builder_produces_the_envelope() {
    let error = TrailError::new(ErrorCode::DeviceNotReady, "Not started.")
        .retryable(true)
        .detail("state", "stopped")
        .correlation_id("corr-1");
    assert_eq!(error.to_string(), "device_not_ready: Not started.");
    let envelope = ErrorEnvelope::from(error);
    let wire = serde_json::to_value(&envelope).unwrap();
    assert_eq!(
        wire,
        json!({
            "ok": false,
            "error": {
                "code": "device_not_ready",
                "message": "Not started.",
                "retryable": true,
                "correlationId": "corr-1",
                "details": [{ "key": "state", "value": "stopped" }],
                "causes": [],
            },
        })
    );
    assert_eq!(round_trip::<ErrorEnvelope>(&wire), envelope);
}
