use time::OffsetDateTime;
use trail_base::DevicePlatform;

use crate::{
    PhysicalDevicePairing, PhysicalDevicePairingDiagnostic, PhysicalDevicePairingMethod,
    PhysicalDevicePairingRequest, PhysicalDevicePairingSecret, PhysicalDevicePairingState,
    PhysicalDevicePairingTicket, SafeDiagnostic,
};

#[test]
fn a_pairing_secret_never_prints_its_value() {
    let secret = PhysicalDevicePairingSecret::new("347291");
    assert_eq!(secret.to_string(), "<redacted>");
    assert_eq!(format!("{secret:?}"), "<redacted>");
    assert_eq!(secret.with_value(str::to_owned), "347291");
}

#[test]
fn a_request_prints_without_its_code() {
    let request = PhysicalDevicePairingRequest {
        platform: DevicePlatform::Android,
        method: PhysicalDevicePairingMethod::Code,
        code: Some(PhysicalDevicePairingSecret::new("347291")),
        address: Some("192.0.2.2:40000".into()),
    };
    assert!(!format!("{request:?}").contains("347291"));
}

#[test]
fn a_ticket_prints_without_its_qr_payload_and_an_attempt_has_no_field_for_one() {
    let pairing = PhysicalDevicePairing {
        id: "p1".into(),
        platform: DevicePlatform::Android,
        method: PhysicalDevicePairingMethod::Qr,
        state: PhysicalDevicePairingState::WaitingForScan,
        device_id: None,
        diagnostic: None,
        started_at: OffsetDateTime::UNIX_EPOCH,
        expires_at: OffsetDateTime::UNIX_EPOCH + time::Duration::seconds(120),
    };
    let ticket = PhysicalDevicePairingTicket::new(
        pairing.clone(),
        Some("WIFI:T:ADB;S:trail-1;P:secret123456;;".into()),
    );
    assert!(!ticket.to_string().contains("secret123456"));
    assert!(!format!("{ticket:?}").contains("secret123456"));
    let encoded = serde_json::to_string(&pairing).unwrap();
    assert!(!encoded.contains("qrPayload"));
    assert!(!encoded.contains("secret123456"));
    assert!(!encoded.to_lowercase().contains("code\""));
    assert!(encoded.contains(r#""startedAt":"1970-01-01T00:00:00Z""#));
}

#[test]
fn only_the_ends_of_an_attempt_are_terminal() {
    use PhysicalDevicePairingState as S;
    let terminal: Vec<_> = S::ALL
        .iter()
        .copied()
        .filter(|state| state.is_terminal())
        .collect();
    assert_eq!(
        terminal,
        [
            S::Connected,
            S::PairedNotConnected,
            S::Failed,
            S::Cancelled,
            S::Expired
        ]
    );
}

#[test]
fn the_failure_codes_are_the_stable_wire_strings() {
    assert_eq!(
        PhysicalDevicePairingDiagnostic::LocalNetworkDenied.as_str(),
        "adb_local_network_denied"
    );
    assert_eq!(
        PhysicalDevicePairingDiagnostic::PairingExpired.as_str(),
        "pairing_expired"
    );
    assert_eq!(
        PhysicalDevicePairingDiagnostic::PairingRejected.diagnostic("m", Vec::new()),
        SafeDiagnostic::new("pairing_rejected", "m", Vec::new())
    );
}
