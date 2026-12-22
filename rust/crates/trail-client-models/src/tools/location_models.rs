//! A device's simulated position.

use serde::{Deserialize, Serialize};

use crate::{
    ResponseMetadata, Timestamp, TrailClientError, TrailClientErrorCode, TrailErrorDetail,
};
use crate::{invalid_output, is_canonical_identifier, wire_metadata};

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct LocationCoordinates {
    #[serde(serialize_with = "crate::numbers")]
    pub latitude: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub longitude: f64,
}

impl LocationCoordinates {
    pub fn new(latitude: f64, longitude: f64) -> Result<Self, TrailClientError> {
        validate_coordinates(latitude, longitude)?;
        Ok(Self {
            latitude,
            longitude,
        })
    }

    /// A point taken as reported, with no range check.
    pub(crate) fn as_reported(latitude: f64, longitude: f64) -> Self {
        Self {
            latitude,
            longitude,
        }
    }
}

crate::wire_enum! {
    LocationMutation {
        Set => "set",
        Clear => "clear",
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LocationMutationResult {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub mutation: LocationMutation,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub coordinates: Option<LocationCoordinates>,
    pub metadata: ResponseMetadata,
}

fn validate_coordinates(latitude: f64, longitude: f64) -> Result<(), TrailClientError> {
    let invalid = |message: &str, field: &str| {
        Err(
            TrailClientError::new(TrailClientErrorCode::InvalidArgument, message)
                .with_details(vec![TrailErrorDetail::new("field", field)]),
        )
    };
    if !(latitude.is_finite() && (-90.0..=90.0).contains(&latitude)) {
        return invalid(
            "Latitude must be finite and between -90 and 90 degrees.",
            "latitude",
        );
    }
    if !(longitude.is_finite() && (-180.0..=180.0).contains(&longitude)) {
        return invalid(
            "Longitude must be finite and between -180 and 180 degrees.",
            "longitude",
        );
    }
    Ok(())
}

// Reading the wire.

pub(crate) fn wire_timestamp(text: &str, field: &str) -> Result<Timestamp, TrailClientError> {
    Timestamp::parse(text).ok_or_else(|| invalid_output(field))
}

/// A request may name its device by a selector; every successful response carries the device's
/// canonical identity.
pub(crate) fn validate_resolved_device_id(
    device_id: &str,
    context: &str,
) -> Result<(), TrailClientError> {
    if device_id.len() <= 1_024 && is_canonical_identifier(device_id) {
        return Ok(());
    }
    Err(TrailClientError::new(
        TrailClientErrorCode::ProtocolMismatch,
        "The daemon returned an invalid resolved device identity.",
    )
    .with_details(vec![TrailErrorDetail::new("context", context)]))
}

impl From<LocationCoordinates> for trail_api::LocationCoordinates {
    fn from(source: LocationCoordinates) -> Self {
        Self {
            latitude: source.latitude,
            longitude: source.longitude,
        }
    }
}

impl TryFrom<trail_api::LocationMutationResponse> for LocationMutationResult {
    type Error = TrailClientError;

    fn try_from(source: trail_api::LocationMutationResponse) -> Result<Self, TrailClientError> {
        let generation = u64::try_from(source.generation)
            .ok()
            .filter(|&generation| generation > 0);
        let mutation = match source.mutation {
            trail_api::LocationMutation::Set => LocationMutation::Set,
            trail_api::LocationMutation::Clear => LocationMutation::Clear,
        };
        let Some(generation) = generation.filter(|_| {
            is_canonical_identifier(&source.device_id)
                && is_canonical_identifier(&source.session_id)
                && source.latitude.is_none() == source.longitude.is_none()
        }) else {
            return Err(invalid_output("locationMutation"));
        };
        let invalid_coordinates = || invalid_output("locationMutation.coordinates");
        let coordinates = match (source.latitude, source.longitude) {
            (Some(latitude), Some(longitude)) if mutation == LocationMutation::Set => Some(
                LocationCoordinates::new(latitude, longitude).map_err(|_| invalid_coordinates())?,
            ),
            (None, None) if mutation == LocationMutation::Clear => None,
            _ => return Err(invalid_coordinates()),
        };
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            mutation,
            coordinates,
            metadata: wire_metadata(source.metadata),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn metadata() -> trail_api::ResponseMetadata {
        trail_api::ResponseMetadata {
            protocol_version: trail_api::ProtocolVersion { major: 0, minor: 1 },
            correlation_id: "corr".to_owned(),
        }
    }

    #[test]
    fn coordinates_outside_the_globe_are_refused_by_field() {
        for (latitude, longitude, field) in [
            (90.1, 0.0, "latitude"),
            (f64::NAN, 0.0, "latitude"),
            (0.0, -180.1, "longitude"),
        ] {
            let error = LocationCoordinates::new(latitude, longitude).unwrap_err();
            assert_eq!(error.code, TrailClientErrorCode::InvalidArgument);
            assert_eq!(error.detail("field"), Some(field));
        }
    }

    #[test]
    fn a_mutation_must_carry_coordinates_exactly_when_it_sets() {
        let response = |mutation, latitude| trail_api::LocationMutationResponse {
            device_id: "ios-simulator:fixture".to_owned(),
            session_id: "session".to_owned(),
            generation: 1,
            mutation,
            latitude,
            longitude: latitude,
            metadata: metadata(),
        };
        let set = response(trail_api::LocationMutation::Set, Some(1.0));
        let result = LocationMutationResult::try_from(set).unwrap();
        let printed = serde_json::to_value(&result).unwrap();
        assert_eq!(printed["deviceID"], "ios-simulator:fixture");
        assert_eq!(printed["coordinates"]["latitude"].to_string(), "1");
        let clear = response(trail_api::LocationMutation::Clear, None);
        let printed = serde_json::to_value(LocationMutationResult::try_from(clear).unwrap());
        assert!(printed.unwrap().get("coordinates").is_none());
        for wrong in [
            response(trail_api::LocationMutation::Clear, Some(1.0)),
            response(trail_api::LocationMutation::Set, None),
        ] {
            let error = LocationMutationResult::try_from(wrong).unwrap_err();
            assert_eq!(error.detail("field"), Some("locationMutation.coordinates"));
        }
    }
}
