//! Places, saved places and the trip a device makes between them.

use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::wire_metadata;
use crate::{
    LocationCoordinates, ResponseMetadata, Timestamp, TrailClientError, TrailClientErrorCode,
    TrailErrorDetail,
};

crate::wire_enum! {
    LocationTravelMode {
        Walk => "walk",
        Run => "run",
        Bike => "bike",
        Car => "car",
    }
}

/// A named point on the map: what a search returned, what a trip goes to, what the applied\nlocation is titled with. `place_id` is the map resolver's opaque id; a place with one is\nre-resolved before a trip is traced to it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LocationPlace {
    pub name: String,
    /// The address line.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    pub coordinates: LocationCoordinates,
    #[serde(rename = "placeId", skip_serializing_if = "Option::is_none")]
    pub place_id: Option<String>,
}

/// Where a trip goes: exactly one way to name the destination.
#[derive(Debug, Clone, PartialEq)]
pub enum LocationTripDestination {
    /// A resolved item or map point from the app.
    Place(LocationPlace),
    /// A raw point.
    Coordinates(LocationCoordinates),
    /// A map resolver id.
    PlaceId(String),
    /// Free text: the first hit near the origin wins, and the status's `destination` says which.
    Query(String),
}

/// The places a search found, best first.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LocationSearchResult {
    pub places: Vec<LocationPlace>,
    pub metadata: ResponseMetadata,
}

/// A saved place: the recents (pinned first, then by last use, newest first). Unpinned
/// ones are kept up to 30; pinned ones are never pruned.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SavedLocationPlace {
    #[serde(serialize_with = "uppercase_id", deserialize_with = "parse_id")]
    pub id: Uuid,
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    pub coordinates: LocationCoordinates,
    #[serde(rename = "placeId", skip_serializing_if = "Option::is_none")]
    pub place_id: Option<String>,
    pub pinned: bool,
    #[serde(rename = "lastUsedAt")]
    pub last_used_at: Timestamp,
    #[serde(rename = "createdAt")]
    pub created_at: Timestamp,
    #[serde(rename = "updatedAt")]
    pub updated_at: Timestamp,
}

fn uppercase_id<S: serde::Serializer>(id: &Uuid, serializer: S) -> Result<S::Ok, S::Error> {
    serializer.collect_str(&id.as_hyphenated().to_string().to_ascii_uppercase())
}

fn parse_id<'de, D: serde::Deserializer<'de>>(deserializer: D) -> Result<Uuid, D::Error> {
    let text = String::deserialize(deserializer)?;
    Uuid::try_parse(&text).map_err(serde::de::Error::custom)
}

impl SavedLocationPlace {
    /// The place as a trip destination or a teleport target.
    pub fn place(&self) -> LocationPlace {
        LocationPlace {
            name: self.name.clone(),
            detail: self.detail.clone(),
            coordinates: self.coordinates,
            place_id: self.place_id.clone(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LocationPlacesSnapshot {
    pub places: Vec<SavedLocationPlace>,
    pub metadata: ResponseMetadata,
}

impl LocationPlacesSnapshot {
    /// The place to upsert: a saved place keeps its creation time, pin and last use unless the
    /// caller changes them; a new one starts `now`, unpinned.
    #[allow(clippy::too_many_arguments)]
    pub fn saving_place(
        &self,
        id: Uuid,
        name: impl Into<String>,
        detail: Option<String>,
        coordinates: LocationCoordinates,
        place_id: Option<String>,
        pinned: Option<bool>,
        now: Timestamp,
    ) -> SavedLocationPlace {
        let existing = self.places.iter().find(|place| place.id == id);
        let created_at = existing.map_or(now, |place| place.created_at);
        SavedLocationPlace {
            id,
            name: name.into(),
            detail,
            coordinates,
            place_id,
            pinned: pinned
                .or(existing.map(|place| place.pinned))
                .unwrap_or(false),
            last_used_at: existing.map_or(now, |place| place.last_used_at),
            created_at,
            updated_at: now.max(created_at),
        }
    }
}

crate::wire_enum! {
    LocationTripPhase {
        Idle => "idle",
        Routing => "routing",
        Playing => "playing",
        Paused => "paused",
        Stopped => "stopped",
        Completed => "completed",
        Failed => "failed",
    }
}

crate::wire_enum! {
    LocationTripControlAction {
        Pause => "pause",
        Resume => "resume",
        Configure => "configure",
        Stop => "stop",
    }
}

crate::wire_enum! {
    /// Why a trip failed: the daemon's `failureReason`.
    LocationTripFailureReason {
        NoRoute => "noRoute",
        PlaceNotFound => "placeNotFound",
        OriginUnknown => "originUnknown",
        GeoUnavailable => "geoUnavailable",
        Device => "device",
    }
}

/// The device's trip as the daemon reports it. One trip per device; the\nroad itself is on the `locationTripPath` topic under `path_revision`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LocationTripStatus {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    pub phase: LocationTripPhase,
    #[serde(
        rename = "currentSegmentIndex",
        skip_serializing_if = "Option::is_none"
    )]
    pub current_segment_index: Option<i64>,
    #[serde(rename = "currentCoordinates", skip_serializing_if = "Option::is_none")]
    pub current_coordinates: Option<LocationCoordinates>,
    #[serde(rename = "elapsedMilliseconds")]
    pub elapsed_milliseconds: u64,
    #[serde(rename = "distanceMeters", serialize_with = "crate::numbers")]
    pub distance_meters: f64,
    #[serde(rename = "pathDistanceMeters", serialize_with = "crate::numbers")]
    pub path_distance_meters: f64,
    #[serde(rename = "remainingMeters", serialize_with = "crate::numbers")]
    pub remaining_meters: f64,
    #[serde(
        rename = "remainingSeconds",
        skip_serializing_if = "Option::is_none",
        serialize_with = "crate::numbers"
    )]
    pub remaining_seconds: Option<f64>,
    #[serde(rename = "fractionCompleted", serialize_with = "crate::numbers")]
    pub fraction_completed: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mode: Option<LocationTravelMode>,
    #[serde(
        rename = "effectiveSpeedMetersPerSecond",
        skip_serializing_if = "Option::is_none",
        serialize_with = "crate::numbers"
    )]
    pub effective_speed_meters_per_second: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub destination: Option<LocationPlace>,
    #[serde(rename = "pathRevision", skip_serializing_if = "Option::is_none")]
    pub path_revision: Option<u64>,
    #[serde(rename = "failureReason", skip_serializing_if = "Option::is_none")]
    pub failure_reason: Option<LocationTripFailureReason>,
    #[serde(rename = "failureDescription", skip_serializing_if = "Option::is_none")]
    pub failure_description: Option<String>,
    pub metadata: ResponseMetadata,
}

/// The road of the device's trip, published once per trip on the `locationTripPath` topic\n(not on every step). `path_revision` 0 with no points means the device has no trip road.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LocationTripPath {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "pathRevision")]
    pub path_revision: u64,
    pub points: Vec<LocationCoordinates>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub destination: Option<LocationPlace>,
    pub metadata: ResponseMetadata,
}

// Reading the wire.

impl From<trail_api::LocationTravelMode> for LocationTravelMode {
    fn from(source: trail_api::LocationTravelMode) -> Self {
        match source {
            trail_api::LocationTravelMode::Walk => Self::Walk,
            trail_api::LocationTravelMode::Run => Self::Run,
            trail_api::LocationTravelMode::Bike => Self::Bike,
            trail_api::LocationTravelMode::Car => Self::Car,
        }
    }
}

impl From<LocationTravelMode> for trail_api::LocationTravelMode {
    fn from(source: LocationTravelMode) -> Self {
        match source {
            LocationTravelMode::Walk => Self::Walk,
            LocationTravelMode::Run => Self::Run,
            LocationTravelMode::Bike => Self::Bike,
            LocationTravelMode::Car => Self::Car,
        }
    }
}

impl From<trail_api::LocationTripPhase> for LocationTripPhase {
    fn from(source: trail_api::LocationTripPhase) -> Self {
        match source {
            trail_api::LocationTripPhase::Idle => Self::Idle,
            trail_api::LocationTripPhase::Routing => Self::Routing,
            trail_api::LocationTripPhase::Playing => Self::Playing,
            trail_api::LocationTripPhase::Paused => Self::Paused,
            trail_api::LocationTripPhase::Stopped => Self::Stopped,
            trail_api::LocationTripPhase::Completed => Self::Completed,
            trail_api::LocationTripPhase::Failed => Self::Failed,
        }
    }
}

impl From<LocationTripControlAction> for trail_api::LocationTripControlAction {
    fn from(source: LocationTripControlAction) -> Self {
        match source {
            LocationTripControlAction::Pause => Self::Pause,
            LocationTripControlAction::Resume => Self::Resume,
            LocationTripControlAction::Configure => Self::Configure,
            LocationTripControlAction::Stop => Self::Stop,
        }
    }
}

impl From<trail_api::LocationTripFailureReason> for LocationTripFailureReason {
    fn from(source: trail_api::LocationTripFailureReason) -> Self {
        match source {
            trail_api::LocationTripFailureReason::NoRoute => Self::NoRoute,
            trail_api::LocationTripFailureReason::PlaceNotFound => Self::PlaceNotFound,
            trail_api::LocationTripFailureReason::OriginUnknown => Self::OriginUnknown,
            trail_api::LocationTripFailureReason::GeoUnavailable => Self::GeoUnavailable,
            trail_api::LocationTripFailureReason::Device => Self::Device,
        }
    }
}

impl From<&LocationPlace> for trail_api::LocationPlace {
    fn from(source: &LocationPlace) -> Self {
        Self {
            name: source.name.clone(),
            detail: source.detail.clone(),
            coordinates: source.coordinates.into(),
            place_id: source.place_id.clone(),
        }
    }
}

impl From<&SavedLocationPlace> for trail_api::SavedLocationPlace {
    fn from(source: &SavedLocationPlace) -> Self {
        Self {
            id: source.id.as_hyphenated().to_string().to_ascii_uppercase(),
            name: source.name.clone(),
            detail: source.detail.clone(),
            coordinates: source.coordinates.into(),
            place_id: source.place_id.clone(),
            pinned: source.pinned,
            last_used_at: source.last_used_at.to_string(),
            created_at: source.created_at.to_string(),
            updated_at: source.updated_at.to_string(),
        }
    }
}

impl From<&LocationTripDestination> for trail_api::LocationTripDestination {
    fn from(source: &LocationTripDestination) -> Self {
        let mut destination = Self {
            place: None,
            coordinates: None,
            place_id: None,
            query: None,
        };
        match source {
            LocationTripDestination::Place(place) => destination.place = Some(place.into()),
            LocationTripDestination::Coordinates(point) => {
                destination.coordinates = Some((*point).into());
            }
            LocationTripDestination::PlaceId(id) => destination.place_id = Some(id.clone()),
            LocationTripDestination::Query(text) => destination.query = Some(text.clone()),
        }
        destination
    }
}

impl TryFrom<trail_api::LocationPlace> for LocationPlace {
    type Error = TrailClientError;

    fn try_from(source: trail_api::LocationPlace) -> Result<Self, TrailClientError> {
        Ok(Self {
            name: source.name,
            detail: source.detail,
            coordinates: LocationCoordinates::new(
                source.coordinates.latitude,
                source.coordinates.longitude,
            )?,
            place_id: source.place_id,
        })
    }
}

impl TryFrom<trail_api::LocationSearchResponse> for LocationSearchResult {
    type Error = TrailClientError;

    fn try_from(source: trail_api::LocationSearchResponse) -> Result<Self, TrailClientError> {
        Ok(Self {
            places: source
                .places
                .into_iter()
                .map(LocationPlace::try_from)
                .collect::<Result<_, _>>()?,
            metadata: wire_metadata(source.metadata),
        })
    }
}

/// What the daemon sent for a saved place, a trip or a readback does not hold together.
pub(crate) fn invalid_parity(field: &str) -> TrailClientError {
    TrailClientError::new(
        TrailClientErrorCode::ProtocolMismatch,
        "The daemon returned invalid Desktop parity data.",
    )
    .with_details(vec![TrailErrorDetail::new("field", field)])
}

impl TryFrom<trail_api::LocationPlacesResponse> for LocationPlacesSnapshot {
    type Error = TrailClientError;

    fn try_from(source: trail_api::LocationPlacesResponse) -> Result<Self, TrailClientError> {
        let places = source
            .places
            .into_iter()
            .map(|place| {
                let time =
                    |text: &str| Timestamp::parse(text).ok_or_else(|| invalid_parity("place.date"));
                Ok(SavedLocationPlace {
                    id: Uuid::try_parse(&place.id)
                        .ok()
                        .filter(|_| place.id.len() == 36)
                        .ok_or_else(|| invalid_parity("place.id"))?,
                    last_used_at: time(&place.last_used_at)?,
                    created_at: time(&place.created_at)?,
                    updated_at: time(&place.updated_at)?,
                    name: place.name,
                    detail: place.detail,
                    coordinates: LocationCoordinates::new(
                        place.coordinates.latitude,
                        place.coordinates.longitude,
                    )?,
                    place_id: place.place_id,
                    pinned: place.pinned,
                })
            })
            .collect::<Result<_, TrailClientError>>()?;
        Ok(Self {
            places,
            metadata: wire_metadata(source.metadata),
        })
    }
}

/// A point of a trip as the daemon reports it.
fn trip_point(source: trail_api::LocationCoordinates) -> LocationCoordinates {
    LocationCoordinates::as_reported(source.latitude, source.longitude)
}

fn trip_place(source: trail_api::LocationPlace) -> LocationPlace {
    LocationPlace {
        name: source.name,
        detail: source.detail,
        coordinates: trip_point(source.coordinates),
        place_id: source.place_id,
    }
}

impl TryFrom<trail_api::LocationTripStatusResponse> for LocationTripStatus {
    type Error = TrailClientError;

    fn try_from(source: trail_api::LocationTripStatusResponse) -> Result<Self, TrailClientError> {
        let unsigned =
            |value: i64| u64::try_from(value).map_err(|_| invalid_parity("locationTrip"));
        Ok(Self {
            device_id: source.device_id,
            phase: source.phase.into(),
            current_segment_index: source.current_segment_index,
            current_coordinates: source.current_coordinates.map(trip_point),
            elapsed_milliseconds: unsigned(source.elapsed_milliseconds)?,
            distance_meters: source.distance_meters,
            path_distance_meters: source.path_distance_meters,
            remaining_meters: source.remaining_meters,
            remaining_seconds: source.remaining_seconds,
            fraction_completed: source.fraction_completed,
            mode: source.mode.map(Into::into),
            effective_speed_meters_per_second: source.effective_speed_meters_per_second,
            destination: source.destination.map(trip_place),
            path_revision: source.path_revision.map(unsigned).transpose()?,
            failure_reason: source.failure_reason.map(Into::into),
            failure_description: source.failure_description,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<trail_api::LocationTripPathResponse> for LocationTripPath {
    type Error = TrailClientError;

    fn try_from(source: trail_api::LocationTripPathResponse) -> Result<Self, TrailClientError> {
        Ok(Self {
            device_id: source.device_id,
            path_revision: u64::try_from(source.path_revision)
                .map_err(|_| invalid_parity("locationTripPath"))?,
            points: source.points.into_iter().map(trip_point).collect(),
            destination: source.destination.map(trip_place),
            metadata: wire_metadata(source.metadata),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::TrailProtocolVersion;

    #[test]
    fn saving_an_existing_place_keeps_its_creation_time_and_a_new_one_starts_now() {
        let id = Uuid::from_u128(1);
        let created = Timestamp::from_unix_seconds(1_000).unwrap();
        let now = Timestamp::from_unix_seconds(2_000).unwrap();
        let snapshot = LocationPlacesSnapshot {
            places: vec![SavedLocationPlace {
                id,
                name: "Old".to_owned(),
                detail: None,
                coordinates: LocationCoordinates::new(1.0, 2.0).unwrap(),
                place_id: None,
                pinned: false,
                last_used_at: created,
                created_at: created,
                updated_at: created,
            }],
            metadata: ResponseMetadata {
                protocol_version: TrailProtocolVersion::CURRENT,
                correlation_id: "places".to_owned(),
            },
        };
        let coordinates = LocationCoordinates::new(3.0, 4.0).unwrap();
        let save =
            |id, name: &str| snapshot.saving_place(id, name, None, coordinates, None, None, now);

        let updated = save(id, "New");
        let added = save(Uuid::from_u128(2), "Other");

        assert_eq!(updated.created_at, created);
        assert_eq!(updated.updated_at, now);
        assert_eq!(updated.name, "New");
        assert_eq!(added.created_at, now);
        assert_eq!(added.updated_at, now);
    }

    #[test]
    fn a_saved_place_is_written_with_an_uppercase_id_and_without_absent_keys() {
        let place = SavedLocationPlace {
            id: Uuid::from_u128(0xAB),
            name: "Park".to_owned(),
            detail: None,
            coordinates: LocationCoordinates::new(1.5, 2.0).unwrap(),
            place_id: Some("opaque".to_owned()),
            pinned: true,
            last_used_at: Timestamp::from_unix_seconds(0).unwrap(),
            created_at: Timestamp::from_unix_seconds(0).unwrap(),
            updated_at: Timestamp::from_unix_seconds(0).unwrap(),
        };
        let printed = serde_json::to_value(&place).unwrap();
        assert_eq!(printed["id"], "00000000-0000-0000-0000-0000000000AB");
        assert_eq!(printed["placeId"], "opaque");
        assert_eq!(printed["createdAt"], "1970-01-01T00:00:00Z");
        assert!(printed.get("detail").is_none());
        assert_eq!(
            serde_json::from_value::<SavedLocationPlace>(printed).unwrap(),
            place
        );
    }

    #[test]
    fn a_trip_destination_names_exactly_one_thing() {
        let wire = trail_api::LocationTripDestination::from(&LocationTripDestination::Query(
            "park".to_owned(),
        ));
        assert_eq!(
            serde_json::to_value(wire).unwrap(),
            serde_json::json!({"query": "park"})
        );
    }
}
