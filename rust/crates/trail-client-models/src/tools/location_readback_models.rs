//! The position a device reports as applied.

use serde::{Deserialize, Serialize};

use crate::wire_metadata;
use crate::{
    LocationCoordinates, LocationPlace, ResponseMetadata, TrailClientError, invalid_parity,
    validate_resolved_device_id,
};

crate::wire_enum! {
    LocationAppliedProvenance {
        Direct => "direct",
        Trip => "trip",
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum LocationAppliedState {
    #[serde(rename = "set")]
    Set {
        coordinates: LocationCoordinates,
        provenance: LocationAppliedProvenance,
        revision: u64,
    },
    #[serde(rename = "cleared")]
    Cleared {
        provenance: LocationAppliedProvenance,
        revision: u64,
    },
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LocationReadbackResult {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub state: LocationAppliedState,
    /// What titles the position: set by a teleport to a place and by arrival at a trip's
    /// destination; absent for a bare point, a trip step, a stop or a cleared state.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub place: Option<LocationPlace>,
    pub metadata: ResponseMetadata,
}

// Reading the wire.

impl TryFrom<trail_api::LocationReadbackResponse> for LocationReadbackResult {
    type Error = TrailClientError;

    fn try_from(source: trail_api::LocationReadbackResponse) -> Result<Self, TrailClientError> {
        validate_resolved_device_id(&source.device_id, "location.readback")?;
        let (Ok(generation), Ok(revision)) = (
            u64::try_from(source.generation),
            u64::try_from(source.revision),
        ) else {
            return Err(invalid_parity("locationReadback"));
        };
        let provenance = match source.provenance {
            trail_api::LocationAppliedProvenance::Direct => LocationAppliedProvenance::Direct,
            trail_api::LocationAppliedProvenance::Trip => LocationAppliedProvenance::Trip,
        };
        let state = match source.state {
            trail_api::LocationAppliedState::Set => {
                let (Some(latitude), Some(longitude)) = (source.latitude, source.longitude) else {
                    return Err(invalid_parity("coordinates"));
                };
                LocationAppliedState::Set {
                    coordinates: LocationCoordinates::new(latitude, longitude)?,
                    provenance,
                    revision,
                }
            }
            trail_api::LocationAppliedState::Cleared => {
                if source.latitude.is_some() || source.longitude.is_some() {
                    return Err(invalid_parity("coordinates"));
                }
                LocationAppliedState::Cleared {
                    provenance,
                    revision,
                }
            }
        };
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            state,
            place: source.place.map(LocationPlace::try_from).transpose()?,
            metadata: wire_metadata(source.metadata),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_applied_state_is_written_under_its_case_name() {
        let state = LocationAppliedState::Cleared {
            provenance: LocationAppliedProvenance::Trip,
            revision: 3,
        };
        assert_eq!(
            serde_json::to_value(state).unwrap(),
            serde_json::json!({"cleared": {"provenance": "trip", "revision": 3}})
        );
    }
}
