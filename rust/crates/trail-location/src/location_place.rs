use crate::location_models::LocationCoordinates;
use crate::location_places_models::{LocationPlacesError, contract};
use serde::{Deserialize, Deserializer, Serialize};

/// A named point on the map: what a client picked, what a search returned, what the applied state
/// titles. The daemon never stores localized text, so `name` is the resolver's or the caller's own.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[non_exhaustive]
pub struct LocationPlace {
    /// Validated like saved place names (1...256 UTF-8 bytes after trimming).
    pub name: String,
    /// Address line, at most 256 UTF-8 bytes; empty is stored as `None`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    pub coordinates: LocationCoordinates,
    /// Opaque resolver id, at most 512 UTF-8 bytes.
    #[serde(rename = "placeID", skip_serializing_if = "Option::is_none")]
    pub place_id: Option<String>,
}

impl LocationPlace {
    pub const MAXIMUM_DETAIL_BYTES: usize = 256;
    pub const MAXIMUM_PLACE_ID_BYTES: usize = 512;

    pub fn new(
        name: &str,
        detail: Option<&str>,
        coordinates: LocationCoordinates,
        place_id: Option<&str>,
    ) -> Result<Self, LocationPlacesError> {
        let name = contract::validated_name(name)?;
        let detail = contract::validated_detail(detail)?;
        contract::validate_coordinates(coordinates)?;
        let place_id = contract::validated_place_id(place_id)?;
        Ok(Self { name, detail, coordinates, place_id })
    }
}

impl<'de> Deserialize<'de> for LocationPlace {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw {
            name: String,
            detail: Option<String>,
            coordinates: LocationCoordinates,
            #[serde(rename = "placeID")]
            place_id: Option<String>,
        }
        let raw = Raw::deserialize(deserializer)?;
        Self::new(&raw.name, raw.detail.as_deref(), raw.coordinates, raw.place_id.as_deref())
            .map_err(|error| serde::de::Error::custom(format!("Invalid location place. {error}")))
    }
}
