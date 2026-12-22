//! Pairing and connecting a physical device over the network (`/v0/physical-device-pairings`,
//! `/v0/physical-device-connections`, `/v0/device-wifi-connections` and the `devicePairings`
//! topic).
//!
//! What leaves the daemon here never carries the pairing code: the request maps it into a
//! `PhysicalDevicePairingSecret` and no response type has a field for it. The QR payload is the one
//! secret a reply holds, and only the ticket replies do.

use trail_api as api;
use trail_base::DeviceId;
use trail_device::{
    PhysicalDevicePairing, PhysicalDevicePairingMethod, PhysicalDevicePairingRequest,
    PhysicalDevicePairingSecret, PhysicalDevicePairingState, PhysicalDevicePairingTicket,
};

use crate::core::mapping::{
    device_platform, device_platform_wire, diagnostic, milliseconds, same_variants,
};
use crate::core::metadata::metadata;

pub fn physical_device_pairing_request(
    source: &api::PhysicalDevicePairingRequest,
) -> PhysicalDevicePairingRequest {
    PhysicalDevicePairingRequest {
        platform: device_platform(source.platform),
        method: pairing_method(source.method),
        code: source.code.clone().map(PhysicalDevicePairingSecret::new),
        address: source.address.clone(),
    }
}

pub fn physical_device_pairing(source: &PhysicalDevicePairing) -> api::PhysicalDevicePairing {
    api::PhysicalDevicePairing {
        id: source.id.clone(),
        platform: device_platform_wire(source.platform),
        method: pairing_method_wire(source.method),
        state: pairing_state(source.state),
        device_id: source.device_id.as_ref().map(|id| id.as_str().to_owned()),
        diagnostic: source.diagnostic.as_ref().map(diagnostic),
        started_at_milliseconds: milliseconds(source.started_at),
        expires_at_milliseconds: milliseconds(source.expires_at),
    }
}

pub fn physical_device_pairing_ticket(
    source: &PhysicalDevicePairingTicket,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::PhysicalDevicePairingTicketResponse {
    api::PhysicalDevicePairingTicketResponse {
        pairing: physical_device_pairing(&source.pairing),
        qr_payload: source.qr_payload.clone(),
        metadata: metadata(correlation_id, version),
    }
}

pub fn physical_device_pairing_response(
    source: &PhysicalDevicePairing,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::PhysicalDevicePairingResponse {
    api::PhysicalDevicePairingResponse {
        pairing: physical_device_pairing(source),
        metadata: metadata(correlation_id, version),
    }
}

/// The `devicePairings` topic value and nothing more: the attempts, never a secret.
pub fn physical_device_pairings(
    source: &[PhysicalDevicePairing],
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::PhysicalDevicePairingsResponse {
    api::PhysicalDevicePairingsResponse {
        pairings: source.iter().map(physical_device_pairing).collect(),
        metadata: metadata(correlation_id, version),
    }
}

pub fn physical_device_connection_response(
    device_id: Option<&DeviceId>,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::PhysicalDeviceConnectionResponse {
    api::PhysicalDeviceConnectionResponse {
        device_id: device_id.map(|id| id.as_str().to_owned()),
        metadata: metadata(correlation_id, version),
    }
}

same_variants!(fn pairing_method(api::PhysicalDevicePairingMethod) -> PhysicalDevicePairingMethod {
    Qr, Code,
});

same_variants!(fn pairing_method_wire(PhysicalDevicePairingMethod) -> api::PhysicalDevicePairingMethod {
    Qr, Code,
});

same_variants!(fn pairing_state(PhysicalDevicePairingState) -> api::PhysicalDevicePairingState {
    WaitingForScan, Discovering, Pairing, Paired, Connecting, Connected, PairedNotConnected,
    Failed, Cancelled, Expired,
});
