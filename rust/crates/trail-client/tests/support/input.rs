//! The answers the Input tests give and the values they send.

use serde_json::{Value, json};
use trail_client_models::{ApplicationTarget, ElementQuery, ElementQuerySource, InputAction};

use super::metadata;

pub const INPUT_DEVICE: &str = "ios-simulator:11111111-2222-3333-4444-555555555555";
pub const INPUT_APPLICATION: &str = "com.example.Sample";
pub const INPUT_ACTION: &str = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";

pub fn repeated(character: char) -> String {
    std::iter::repeat_n(character, 64).collect()
}

pub fn identified(identifier: &str) -> ElementQuery {
    ElementQuery::new(ElementQuerySource {
        accessibility_identifier: Some(identifier.to_owned()),
        ..ElementQuerySource::default()
    })
    .unwrap()
}

pub fn valued(value: &str) -> ElementQuery {
    ElementQuery::new(ElementQuerySource { value: Some(value.to_owned()), ..ElementQuerySource::default() }).unwrap()
}

pub fn application() -> ApplicationTarget {
    ApplicationTarget::identifier(INPUT_APPLICATION).unwrap()
}

pub fn element_tap(query: ElementQuery) -> InputAction {
    InputAction::Element(trail_client_models::ElementInputAction::Tap { application: application(), query })
}

pub fn snapshot_geometry() -> Value {
    json!({
        "viewportInScreenPoints": { "x": 0, "y": 0, "width": 390, "height": 844 },
        "pixelSize": { "width": 1170, "height": 2532 },
        "scale": 3,
        "orientation": "portrait",
    })
}

fn snapshot() -> Value {
    json!({
        "snapshotId": "snapshot-changed",
        "projection": "canonical",
        "deviceId": INPUT_DEVICE,
        "applicationId": INPUT_APPLICATION,
        "geometry": snapshot_geometry(),
        "quality": "complete",
        "truncated": false,
        "elements": [{
            "elementId": "node-0",
            "stableId": format!("stable-{}", repeated('1')),
            "index": 0,
            "depth": 0,
            "role": "application",
            "platformRole": "Application",
            "frameInScreenPoints": { "x": 0, "y": 0, "width": 390, "height": 844 },
            "enabled": true,
        }],
        "sessionId": "session-r3",
        "generation": 3,
        "mutationSequence": 9,
        "capturedAtMonotonicNanoseconds": 500,
        "semanticFingerprint": repeated('b'),
        "metadata": metadata(),
    })
}

/// A synchronization the daemon ran to `terminal`: `settled`, `changed` or `timedOut`.
pub fn synchronization(terminal: &str) -> Value {
    let settled = terminal == "settled";
    let mut timing = json!({ "firstChangeNanoseconds": 100, "totalNanoseconds": if settled { 300 } else { 100 } });
    if settled {
        timing["settleNanoseconds"] = json!(300);
    }
    json!({
        "mode": if settled { "settled" } else { "change" },
        "terminal": terminal,
        "changed": true,
        "observationCount": 3,
        "baseline": {
            "snapshotId": "snapshot-baseline",
            "deviceId": INPUT_DEVICE,
            "applicationId": INPUT_APPLICATION,
            "sessionId": "session-r3",
            "generation": 3,
            "mutationSequence": 8,
            "semanticFingerprint": repeated('a'),
        },
        "terminalSnapshot": snapshot(),
        "timing": timing,
    })
}

pub fn visual_reference(sequence: u64, fingerprint: char) -> Value {
    json!({
        "deviceId": INPUT_DEVICE,
        "sessionId": "session-r5",
        "generation": 3,
        "mutationSequence": 8,
        "epoch": 2,
        "sequence": sequence,
        "fingerprint": repeated(fingerprint),
    })
}

/// The receipt of an element tap that carried `action_id` out on `device_id`.
pub fn tap_receipt(action_id: &str, device_id: &str, synchronization: Option<Value>) -> Value {
    let mut receipt = json!({
        "actionId": action_id,
        "deviceId": device_id,
        "sessionId": "session-r3",
        "generation": 3,
        "sequence": 9,
        "kind": "tap",
        "scope": "element",
        "outcome": "performed",
        "action": {
            "kind": "tap",
            "scope": "element",
            "application": { "kind": "identifier", "identifier": INPUT_APPLICATION },
            "query": { "accessibilityIdentifier": "continue" },
        },
        "resolution": {
            "method": "liveResolvedPoint",
            "point": { "x": 0.5, "y": 0.5 },
            "frameInScreenPoints": { "x": 20, "y": 40, "width": 120, "height": 44 },
            "geometry": snapshot_geometry(),
        },
        "timing": {
            "queueNanoseconds": 10,
            "resolutionNanoseconds": 20,
            "dispatchNanoseconds": 30,
            "totalNanoseconds": 60,
        },
    });
    if let Some(synchronization) = synchronization {
        receipt["synchronization"] = synchronization;
    }
    json!({ "receipt": receipt, "metadata": metadata() })
}

/// The receipt of a fill, echoing `typed_field`.
pub fn fill_receipt(action_id: &str, typed_field: Value) -> Value {
    json!({
        "receipt": {
            "actionId": action_id,
            "deviceId": INPUT_DEVICE,
            "sessionId": "session-r3",
            "generation": 3,
            "sequence": 9,
            "kind": "fill",
            "scope": "element",
            "outcome": "performed",
            "action": {
                "kind": "fill",
                "scope": "element",
                "application": { "kind": "identifier", "identifier": INPUT_APPLICATION },
                "query": { "accessibilityIdentifier": "cpf" },
                "textUTF8ByteCount": 11,
            },
            "timing": {
                "queueNanoseconds": 10,
                "resolutionNanoseconds": 20,
                "dispatchNanoseconds": 30,
                "totalNanoseconds": 60,
            },
            "typedField": typed_field,
        },
        "metadata": metadata(),
    })
}
