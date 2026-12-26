//! Daemon answers with every optional field populated, so a schema that forgets a model field fails
//! the conformance checks instead of failing a real client.

use serde_json::{Value, json};
use trail_client_models::*;

use super::daemon::{metadata, model};

pub fn full_geometry() -> Value {
    json!({
        "viewportInScreenPoints": { "x": 0, "y": 0, "width": 390, "height": 844 },
        "pixelSize": { "width": 1170, "height": 2532 },
        "scale": 3,
        "orientation": "portrait",
        "devicePhysicalOrientation": "portrait",
        "display": {
            "identifier": 1,
            "panelCount": 2,
            "posture": "unfolded",
            "nativePixelSize": { "width": 2532, "height": 1170 },
            "contentRotation": 1,
        },
        "cornerRadii": { "topLeft": 95, "topRight": 96, "bottomRight": 97, "bottomLeft": 98 },
    })
}

pub fn full_snapshot_wire(device_id: &str, application_id: &str) -> Value {
    json!({
        "snapshotId": "snapshot-conformance",
        "projection": "agent",
        "deviceId": device_id,
        "applicationId": application_id,
        "geometry": full_geometry(),
        "quality": "truncated",
        "truncated": true,
        "truncationReason": "element_limit",
        "omittedElementCount": 12,
        "elements": [{
            "elementId": "element-1",
            "stableId": "stable-1",
            // The agent projection is flat: no parent links, depth zero.
            "index": 1,
            "depth": 0,
            "role": "textField",
            "platformRole": "XCUIElementTypeTextField",
            "accessibilityIdentifier": "email",
            "label": "Email",
            "title": "Email address",
            "value": "Ada Lovelace",
            "placeholder": "Email",
            "frameInScreenPoints": { "x": 10, "y": 20, "width": 100, "height": 44 },
            "enabled": true,
            "focused": true,
            "selected": false,
        }],
        "sessionId": "session-conformance",
        "generation": 4,
        "mutationSequence": 7,
        "capturedAtMonotonicNanoseconds": 20,
        "semanticFingerprint": "b".repeat(64),
        "metadata": metadata(),
    })
}

pub fn full_synchronization_wire(device_id: &str, application_id: &str) -> Value {
    let snapshot: PerceptionSnapshot = model(full_snapshot_wire(device_id, application_id));
    let visual = json!({
        "deviceId": device_id,
        "sessionId": "session-conformance",
        "generation": 4,
        "mutationSequence": 7,
        "epoch": 2,
        "sequence": 5,
        "fingerprint": "c".repeat(64),
    });
    json!({
        "mode": "settled",
        "signal": "semanticAndVisual",
        "terminal": "timedOut",
        "changed": true,
        "observationCount": 3,
        "baseline": serde_json::to_value(snapshot.reference()).unwrap(),
        "terminalSnapshot": full_snapshot_wire(device_id, application_id),
        "visualBaseline": visual,
        "terminalVisualObservation": visual,
        "timing": { "firstChangeNanoseconds": 10, "settleNanoseconds": 20, "totalNanoseconds": 30 },
        "failureCode": "timeout",
    })
}
