//! What the daemon says about folding, locking and pairing a device, as the client's models.

use crate::support;

use serde_json::{Value, json};
use support::{FakeDaemon, metadata};
use trail_client::{TrailObservationPayloadKey, TrailObservationTopic, mapped};
use trail_client_models::{
    DeviceFoldChangeResult, DeviceLockState, DevicePhysicalOrientation, DevicePose, DevicePosture,
    PhysicalDeviceConnectionResult, PhysicalDevicePairing, PhysicalDevicePairingList, PhysicalDevicePairingMethod,
    PhysicalDevicePairingState, PhysicalDevicePairingTicket, ScreenDisplay, SessionProbeResult, Timestamp,
};

const PAIRED: &str = "android-device:TESTSERIAL01";

fn wire<T: serde::de::DeserializeOwned>(value: Value) -> T {
    serde_json::from_value(value).unwrap()
}

fn display(identifier: i64, panel_count: i64, posture: Option<&str>, size: [i64; 2], rotation: i64) -> Value {
    let mut display = json!({
        "identifier": identifier,
        "panelCount": panel_count,
        "nativePixelSize": { "width": size[0], "height": size[1] },
        "contentRotation": rotation,
    });
    if let Some(posture) = posture {
        display["posture"] = json!(posture);
    }
    display
}

#[test]
fn a_screen_display_maps_and_a_posture_without_a_second_panel_is_refused() {
    let mapped_display = |value| ScreenDisplay::try_from(wire::<trail_api::ScreenDisplay>(value));
    let foldable = mapped_display(display(3, 2, Some("unfolded"), [2006, 2852], 1)).unwrap();
    assert!(foldable.is_foldable());
    assert_eq!(foldable.posture, Some(DevicePosture::Unfolded));
    let invalid = [
        display(1, 1, Some("folded"), [1, 1], 0),
        display(3, 2, None, [1, 1], 0),
        display(3, 2, Some("folded"), [1, 1], 5),
    ];
    for value in invalid {
        assert!(mapped_display(value.clone()).is_err(), "{value}");
    }
}

#[test]
fn fold_receipts_keep_a_missing_hinge_reading_absent_and_map_pose_and_orientation() {
    let response: trail_api::DeviceFoldChangeResponse = wire(json!({
        "deviceId": "ios-simulator:duo",
        "sessionId": "session-1",
        "generation": 1,
        "sequence": 2,
        "before": {
            "posture": "folded", "displayIdentifier": 1, "panelCount": 2,
            "supportedPoses": ["closed", "tent", "laptop", "book", "open"],
        },
        "after": {
            "posture": "unfolded", "hingeAngleDegrees": 180, "displayIdentifier": 3, "panelCount": 2,
            "orientation": "landscapeLeft", "pose": "open", "supportedPoses": ["closed", "laptop", "book", "open"],
        },
        "durationMilliseconds": 1500,
        "metadata": metadata(),
    }));

    let result = DeviceFoldChangeResult::try_from(response).unwrap();

    assert_eq!(result.before.hinge_angle_degrees, None);
    assert_eq!(result.before.pose, None);
    assert_eq!(result.before.orientation, None);
    assert_eq!(result.after.posture, DevicePosture::Unfolded);
    assert_eq!(result.after.pose, Some(DevicePose::Open));
    assert_eq!(result.after.orientation, Some(DevicePhysicalOrientation::LandscapeLeft));
    assert_eq!(result.before.supported_poses, DevicePose::ALL);
    let after = [DevicePose::Closed, DevicePose::Laptop, DevicePose::Book, DevicePose::Open];
    assert_eq!(result.after.supported_poses, after);
}

#[test]
fn every_wire_pose_maps_both_ways() {
    for &pose in DevicePose::ALL {
        let written = trail_api::DevicePose::from(pose);
        assert_eq!(DevicePose::from(written), pose);
        assert_eq!(written.as_str(), pose.as_str());
    }
}

#[test]
fn every_wire_lock_state_maps_to_the_clients() {
    let pairs = [
        (trail_api::DeviceLockState::Locked, DeviceLockState::Locked),
        (trail_api::DeviceLockState::Unlocking, DeviceLockState::Unlocking),
        (trail_api::DeviceLockState::Unlocked, DeviceLockState::Unlocked),
    ];
    for (source, expected) in pairs {
        assert_eq!(DeviceLockState::from(source), expected);
    }
}

#[test]
fn a_probe_without_a_device_lock_reads_as_absent_and_writes_nothing() {
    let probe = json!({
        "session": {
            "deviceId": "ios:one", "sessionId": "s", "daemonBootId": "d", "generation": 1,
            "state": "ready", "readiness": "ready", "owners": [], "claims": [], "refcount": 0,
            "health": "healthy", "createdMonotonicNanoseconds": 1, "staleReleaseCount": 0,
        },
        "released": true,
        "roundTripMilliseconds": 1,
        "metadata": metadata(),
    });
    let unlocked: trail_api::SessionProbeResponse = wire(probe.clone());
    assert!(unlocked.device_lock.is_none());
    let written = serde_json::to_value(SessionProbeResult::try_from(unlocked).unwrap()).unwrap();
    assert_eq!(written.get("deviceLock"), None);

    let mut locked = probe;
    locked["deviceLock"] = json!("locked");
    let locked = SessionProbeResult::try_from(wire::<trail_api::SessionProbeResponse>(locked)).unwrap();
    assert_eq!(locked.device_lock, Some(DeviceLockState::Locked));
}

fn pairing(state: &str, device_id: Option<&str>) -> Value {
    let mut pairing = json!({
        "id": "p1", "platform": "android", "method": "qr", "state": state,
        "startedAtMilliseconds": 1_800_000_000_000_i64, "expiresAtMilliseconds": 1_800_000_120_000_i64,
    });
    if let Some(device_id) = device_id {
        pairing["deviceId"] = json!(device_id);
    }
    pairing
}

fn mapped_pairing(value: Value) -> Result<PhysicalDevicePairing, trail_client_models::TrailClientError> {
    PhysicalDevicePairing::try_from(wire::<trail_api::PhysicalDevicePairing>(value))
}

#[test]
fn a_pairing_attempt_maps_with_its_dates_device_and_diagnostic() {
    let mut value = pairing("failed", Some(PAIRED));
    value["diagnostic"] = json!({ "code": "pairing_rejected", "message": "refused" });

    let attempt = mapped_pairing(value).unwrap();

    assert_eq!(attempt.state, PhysicalDevicePairingState::Failed);
    assert!(attempt.state.is_terminal());
    assert_eq!(attempt.platform.as_str(), "android");
    assert_eq!(attempt.method, PhysicalDevicePairingMethod::Qr);
    assert_eq!(attempt.device_id.as_deref(), Some(PAIRED));
    assert_eq!(attempt.diagnostic.map(|diagnostic| diagnostic.code).as_deref(), Some("pairing_rejected"));
    assert_eq!(Some(attempt.started_at), Timestamp::from_unix_seconds(1_800_000_000));
    assert_eq!(Some(attempt.expires_at), Timestamp::from_unix_seconds(1_800_000_120));
}

#[test]
fn a_pairing_with_an_empty_id_or_device_id_is_invalid_output() {
    let mut without_id = pairing("failed", None);
    without_id["id"] = json!("");
    assert!(mapped_pairing(without_id).is_err());
    assert!(mapped_pairing(pairing("waitingForScan", Some(""))).is_err());
}

#[test]
fn a_pairing_ticket_keeps_the_qr_payload_and_prints_without_it() {
    let ticket = |payload: &str| {
        PhysicalDevicePairingTicket::try_from(wire::<trail_api::PhysicalDevicePairingTicketResponse>(json!({
            "pairing": pairing("waitingForScan", None),
            "qrPayload": payload,
            "metadata": metadata(),
        })))
    };
    let payload = "WIFI:T:ADB;S:trail-1;P:abcdef123456;;";

    let kept = ticket(payload).unwrap();

    assert_eq!(kept.qr_payload.as_deref(), Some(payload));
    assert!(!kept.to_string().contains("abcdef123456"));
    assert!(!format!("{kept:?}").contains("abcdef123456"));
    assert!(ticket("").is_err());
}

#[test]
fn the_pairings_topic_value_decodes_the_list_the_daemon_pushes() {
    let mut attempt = pairing("pairedNotConnected", Some(PAIRED));
    attempt["method"] = json!("code");
    let message = json!({ "value": { "pairings": [attempt], "metadata": metadata() } }).to_string();

    let topic = TrailObservationTopic::<trail_api::PhysicalDevicePairingsResponse>::device_pairings();
    assert_eq!(topic.name, "devicePairings");
    assert_eq!(topic.device_id, None);
    let answer = topic.decode(&message, TrailObservationPayloadKey::Value).unwrap();
    let list: PhysicalDevicePairingList = mapped(answer).unwrap();

    let states: Vec<PhysicalDevicePairingState> = list.pairings.iter().map(|attempt| attempt.state).collect();
    assert_eq!(states, [PhysicalDevicePairingState::PairedNotConnected]);
    assert_eq!(list.pairings[0].device_id.as_deref(), Some(PAIRED));
}

#[test]
fn a_connection_result_names_the_device_only_when_the_daemon_did() {
    let connection = |device_id: Option<&str>| {
        let mut response = json!({ "metadata": metadata() });
        if let Some(device_id) = device_id {
            response["deviceId"] = json!(device_id);
        }
        PhysicalDeviceConnectionResult::try_from(wire::<trail_api::PhysicalDeviceConnectionResponse>(response))
    };
    assert_eq!(connection(None).unwrap().device_id, None);
    assert_eq!(connection(Some(PAIRED)).unwrap().device_id.as_deref(), Some(PAIRED));
    assert!(connection(Some("")).is_err());
}

#[tokio::test]
async fn disconnecting_a_devices_wifi_sends_its_device_id_and_no_address() {
    let daemon = FakeDaemon::start(|_, _| (200, json!({ "deviceId": PAIRED, "metadata": metadata() }))).await;
    let (client, _) = daemon.client();

    let result = client.disconnect_device_wifi(PAIRED).await.unwrap();

    assert_eq!(daemon.last_body(), json!({ "platform": "android", "deviceId": PAIRED }));
    assert_eq!(result.device_id.as_deref(), Some(PAIRED));
}
