//! Physical device pairing as client models.

use trail_base::DevicePlatform;

use super::*;

const PAIRING: &str = "physicalDevicePairing";

fn milliseconds(value: i64) -> Result<Timestamp, TrailClientError> {
    Timestamp::from_unix_milliseconds(value)
        .filter(|_| value >= 0)
        .ok_or_else(|| invalid_output(PAIRING))
}

impl TryFrom<trail_api::PhysicalDevicePairing> for PhysicalDevicePairing {
    type Error = TrailClientError;

    fn try_from(source: trail_api::PhysicalDevicePairing) -> Result<Self, Self::Error> {
        let platform = DevicePlatform::ALL
            .into_iter()
            .find(|platform| platform.as_str() == source.platform.as_str())
            .ok_or_else(|| invalid_output(PAIRING))?;
        if source.id.is_empty() || source.device_id.as_deref() == Some("") {
            return Err(invalid_output(PAIRING));
        }
        Ok(Self {
            platform,
            method: mapped(
                source.method.as_str(),
                PhysicalDevicePairingMethod::from_raw,
                PAIRING,
            )?,
            state: mapped(
                source.state.as_str(),
                PhysicalDevicePairingState::from_raw,
                PAIRING,
            )?,
            id: source.id,
            device_id: source.device_id,
            diagnostic: source.diagnostic.map(safe_diagnostic),
            started_at: milliseconds(source.started_at_milliseconds)?,
            expires_at: milliseconds(source.expires_at_milliseconds)?,
        })
    }
}

impl TryFrom<trail_api::PhysicalDevicePairingTicketResponse> for PhysicalDevicePairingTicket {
    type Error = TrailClientError;

    fn try_from(
        source: trail_api::PhysicalDevicePairingTicketResponse,
    ) -> Result<Self, Self::Error> {
        if source.qr_payload.as_deref() == Some("") {
            return Err(invalid_output("physicalDevicePairing.qrPayload"));
        }
        Ok(Self {
            pairing: source.pairing.try_into()?,
            qr_payload: source.qr_payload,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<trail_api::PhysicalDevicePairingsResponse> for PhysicalDevicePairingList {
    type Error = TrailClientError;

    fn try_from(source: trail_api::PhysicalDevicePairingsResponse) -> Result<Self, Self::Error> {
        Ok(Self {
            pairings: source
                .pairings
                .into_iter()
                .map(PhysicalDevicePairing::try_from)
                .collect::<Result<_, _>>()?,
            metadata: wire_metadata(source.metadata),
        })
    }
}
