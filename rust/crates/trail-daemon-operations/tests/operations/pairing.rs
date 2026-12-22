//! Pairing of physical devices: how an attempt's state crosses the wire and which device a
//! disconnection names.

use serde_json::json;
use time::OffsetDateTime;
use trail_api::ProtocolVersion;
use trail_base::TrailErrorCode;
use trail_device::{DevicePlatform, PhysicalDevicePairing, PhysicalDevicePairingMethod, PhysicalDevicePairingState};

use crate::support::Daemon;

#[test]
fn every_pairing_state_crosses_the_wire_under_its_own_name() {
    for &state in PhysicalDevicePairingState::ALL {
        let pairing = PhysicalDevicePairing {
            id: "p1".to_owned(),
            platform: DevicePlatform::Android,
            method: PhysicalDevicePairingMethod::Qr,
            state,
            device_id: None,
            diagnostic: None,
            started_at: OffsetDateTime::from_unix_timestamp(1_800_000_000).unwrap(),
            expires_at: OffsetDateTime::from_unix_timestamp(1_800_000_120).unwrap(),
        };
        let list = trail_wire::physical_device_pairings(&[pairing], "c1", ProtocolVersion::CURRENT);
        assert_eq!(serde_json::to_value(&list).unwrap()["pairings"][0]["state"], state.as_str());
    }
}

#[tokio::test]
async fn a_disconnection_with_both_an_address_and_a_device_or_with_neither_is_refused() {
    let daemon = Daemon::new();
    let both = json!({ "platform": "android", "address": "192.0.2.2:5555", "deviceId": "android-device:TESTSERIAL01" });
    let refused = daemon.refusal("disconnectPhysicalDevice", &both).await;
    assert_eq!(refused.code, TrailErrorCode::InvalidArgument);

    let neither = daemon.refusal("disconnectPhysicalDevice", &json!({ "platform": "android" })).await;
    assert_eq!(neither.code, TrailErrorCode::InvalidArgument);
    assert_eq!(neither.detail_value("field"), Some("deviceId"));
}
