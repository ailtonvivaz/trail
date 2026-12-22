use crate::json_file::iso8601;
use crate::location_models::LocationCoordinates;
use crate::location_place::LocationPlace;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use std::collections::HashSet;
use std::fmt;
use time::OffsetDateTime;
use trail_logging::{Area, Logger};
use uuid::Uuid;

pub(crate) static LOG: Logger = Logger::new(Area::Tools, "location");

pub struct LocationPlacesLimits;

impl LocationPlacesLimits {
    pub const MAXIMUM_PLACES: usize = 500;
    pub const MAXIMUM_NAME_BYTES: usize = 256;
    pub const MAXIMUM_STORE_BYTES: usize = 16 * 1_024 * 1_024;
    /// A trip's road path after simplification.
    pub const MAXIMUM_POINTS_PER_TRIP_PATH: usize = 5_000;
    /// Unpinned places kept as recents; pinned ones are never pruned.
    pub const MAXIMUM_UNPINNED_RECENTS: usize = 30;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum LocationTravelMode {
    Walk,
    Run,
    Bike,
    Car,
}

impl LocationTravelMode {
    pub const ALL: [Self; 4] = [Self::Walk, Self::Run, Self::Bike, Self::Car];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Walk => "walk",
            Self::Run => "run",
            Self::Bike => "bike",
            Self::Car => "car",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }

    pub const fn default_speed_meters_per_second(self) -> f64 {
        match self {
            Self::Walk => 1.4,
            Self::Run => 2.9,
            Self::Bike => 5.6,
            Self::Car => 16.7,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum LocationPlacesError {
    InvalidValue { field: &'static str, reason: String },
    LimitExceeded { resource: &'static str, maximum: usize },
    CorruptStore,
    StorageFailure { operation: &'static str, description: String },
}

impl fmt::Display for LocationPlacesError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidValue { field, reason } => write!(f, "Invalid {field}: {reason}"),
            Self::LimitExceeded { resource, maximum } => write!(f, "The {resource} limit of {maximum} was exceeded."),
            Self::CorruptStore => f.write_str("The saved places file is invalid or corrupt."),
            Self::StorageFailure { operation, description } => {
                write!(f, "Location places {operation} failed: {description}")
            }
        }
    }
}

impl std::error::Error for LocationPlacesError {}

fn upper_uuid<S: Serializer>(id: &Uuid, serializer: S) -> Result<S::Ok, S::Error> {
    serializer.collect_str(&id.hyphenated().to_string().to_ascii_uppercase())
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[non_exhaustive]
pub struct SavedLocationPlace {
    #[serde(serialize_with = "upper_uuid")]
    pub id: Uuid,
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    pub coordinates: LocationCoordinates,
    #[serde(rename = "placeID", skip_serializing_if = "Option::is_none")]
    pub place_id: Option<String>,
    pub pinned: bool,
    #[serde(rename = "lastUsedAt", with = "iso8601")]
    pub last_used_at: OffsetDateTime,
    #[serde(rename = "createdAt", with = "iso8601")]
    pub created_at: OffsetDateTime,
    #[serde(rename = "updatedAt", with = "iso8601")]
    pub updated_at: OffsetDateTime,
}

/// The fields a changed copy of a saved place takes; `None` keeps the current value.
#[derive(Debug, Default)]
pub(crate) struct PlaceChanges {
    pub name: Option<String>,
    pub detail: Option<Option<String>>,
    pub coordinates: Option<LocationCoordinates>,
    pub place_id: Option<Option<String>>,
    pub pinned: Option<bool>,
    pub last_used_at: Option<OffsetDateTime>,
}

impl SavedLocationPlace {
    #[expect(clippy::too_many_arguments, reason = "one argument per stored field")]
    pub fn new(
        id: Uuid,
        name: &str,
        detail: Option<&str>,
        coordinates: LocationCoordinates,
        place_id: Option<&str>,
        pinned: bool,
        last_used_at: OffsetDateTime,
        created_at: OffsetDateTime,
        updated_at: OffsetDateTime,
    ) -> Result<Self, LocationPlacesError> {
        let name = contract::validated_name(name)?;
        let detail = contract::validated_detail(detail)?;
        contract::validate_coordinates(coordinates)?;
        let place_id = contract::validated_place_id(place_id)?;
        contract::validate_dates(created_at, updated_at)?;
        Ok(Self { id, name, detail, coordinates, place_id, pinned, last_used_at, created_at, updated_at })
    }

    /// The same place with other fields; validation runs again.
    pub(crate) fn replacing(
        &self,
        changes: PlaceChanges,
        updated_at: OffsetDateTime,
    ) -> Result<Self, LocationPlacesError> {
        Self::new(
            self.id,
            changes.name.as_deref().unwrap_or(&self.name),
            changes.detail.unwrap_or_else(|| self.detail.clone()).as_deref(),
            changes.coordinates.unwrap_or(self.coordinates),
            changes.place_id.unwrap_or_else(|| self.place_id.clone()).as_deref(),
            changes.pinned.unwrap_or(self.pinned),
            changes.last_used_at.unwrap_or(self.last_used_at),
            self.created_at,
            updated_at.max(self.created_at),
        )
    }

    pub fn as_place(&self) -> Result<LocationPlace, LocationPlacesError> {
        LocationPlace::new(&self.name, self.detail.as_deref(), self.coordinates, self.place_id.as_deref())
    }
}

impl<'de> Deserialize<'de> for SavedLocationPlace {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw {
            id: Uuid,
            name: String,
            detail: Option<String>,
            coordinates: LocationCoordinates,
            #[serde(rename = "placeID")]
            place_id: Option<String>,
            pinned: bool,
            #[serde(rename = "lastUsedAt", with = "iso8601")]
            last_used_at: OffsetDateTime,
            #[serde(rename = "createdAt", with = "iso8601")]
            created_at: OffsetDateTime,
            #[serde(rename = "updatedAt", with = "iso8601")]
            updated_at: OffsetDateTime,
        }
        let raw = Raw::deserialize(deserializer)?;
        Self::new(
            raw.id,
            &raw.name,
            raw.detail.as_deref(),
            raw.coordinates,
            raw.place_id.as_deref(),
            raw.pinned,
            raw.last_used_at,
            raw.created_at,
            raw.updated_at,
        )
        .map_err(|error| serde::de::Error::custom(format!("Invalid saved location place. {error}")))
    }
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[non_exhaustive]
pub struct LocationPlacesSnapshot {
    pub places: Vec<SavedLocationPlace>,
}

impl LocationPlacesSnapshot {
    /// Same-place radius for `remembering` when the resolver gave no id.
    const SAME_PLACE_RADIUS_METERS: f64 = 25.0;

    pub fn new(places: Vec<SavedLocationPlace>) -> Result<Self, LocationPlacesError> {
        contract::validate_places(&places)?;
        Ok(Self { places })
    }

    /// Pinned first, then most recently used; ties break on creation date then id so every client
    /// and the CLI list the same order.
    pub fn recents(&self) -> Vec<SavedLocationPlace> {
        let mut sorted = self.places.clone();
        sorted.sort_by(|a, b| {
            b.pinned
                .cmp(&a.pinned)
                .then_with(|| b.last_used_at.cmp(&a.last_used_at))
                .then_with(|| b.created_at.cmp(&a.created_at))
                .then_with(|| a.id.cmp(&b.id))
        });
        sorted
    }

    /// Records a use of `place`: updates the matching saved place (same `place_id`, else within
    /// 25 m with the same name; keeps id, pin and creation date) or adds one, then prunes the
    /// unpinned recents beyond `MAXIMUM_UNPINNED_RECENTS`.
    pub fn remembering(&self, place: &LocationPlace, date: OffsetDateTime) -> Result<Self, LocationPlacesError> {
        let mut updated = self.places.clone();
        if let Some(index) = self.matching_index(place) {
            updated[index] = updated[index].replacing(
                PlaceChanges {
                    name: Some(place.name.clone()),
                    detail: Some(place.detail.clone()),
                    coordinates: Some(place.coordinates),
                    place_id: place.place_id.clone().map(Some),
                    last_used_at: Some(date),
                    pinned: None,
                },
                date,
            )?;
        } else {
            updated.push(SavedLocationPlace::new(
                Uuid::new_v4(),
                &place.name,
                place.detail.as_deref(),
                place.coordinates,
                place.place_id.as_deref(),
                false,
                date,
                date,
                date,
            )?);
        }
        Self::new(updated)?.pruning_recents()
    }

    /// Drops the oldest unpinned places beyond `MAXIMUM_UNPINNED_RECENTS`; pinned are never
    /// dropped.
    pub fn pruning_recents(&self) -> Result<Self, LocationPlacesError> {
        let unpinned: Vec<_> = self.recents().into_iter().filter(|place| !place.pinned).collect();
        if unpinned.len() <= LocationPlacesLimits::MAXIMUM_UNPINNED_RECENTS {
            return Ok(self.clone());
        }
        let dropped: HashSet<Uuid> =
            unpinned.iter().skip(LocationPlacesLimits::MAXIMUM_UNPINNED_RECENTS).map(|place| place.id).collect();
        Self::new(self.places.iter().filter(|place| !dropped.contains(&place.id)).cloned().collect())
    }

    fn matching_index(&self, place: &LocationPlace) -> Option<usize> {
        if let Some(place_id) = &place.place_id
            && let Some(index) = self.places.iter().position(|saved| saved.place_id.as_ref() == Some(place_id))
        {
            return Some(index);
        }
        self.places.iter().position(|saved| {
            saved.name == place.name
                && LocationGeometry::distance_meters(saved.coordinates, place.coordinates)
                    <= Self::SAME_PLACE_RADIUS_METERS
        })
    }
}

impl<'de> Deserialize<'de> for LocationPlacesSnapshot {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw {
            places: Vec<SavedLocationPlace>,
        }
        let raw = Raw::deserialize(deserializer)?;
        Self::new(raw.places)
            .map_err(|error| serde::de::Error::custom(format!("Invalid location places. {error}")))
    }
}

pub(crate) mod contract {
    use super::*;

    pub(crate) fn validated_name(value: &str) -> Result<String, LocationPlacesError> {
        let normalized = value.trim();
        if normalized.is_empty() || normalized.len() > LocationPlacesLimits::MAXIMUM_NAME_BYTES {
            return Err(LocationPlacesError::InvalidValue {
                field: "name",
                reason: format!(
                    "must contain between 1 and {} UTF-8 bytes",
                    LocationPlacesLimits::MAXIMUM_NAME_BYTES
                ),
            });
        }
        Ok(normalized.to_owned())
    }

    pub(crate) fn validated_detail(value: Option<&str>) -> Result<Option<String>, LocationPlacesError> {
        let Some(normalized) = value.map(str::trim).filter(|value| !value.is_empty()) else {
            return Ok(None);
        };
        if normalized.len() > LocationPlace::MAXIMUM_DETAIL_BYTES {
            return Err(LocationPlacesError::InvalidValue {
                field: "detail",
                reason: format!("must contain at most {} UTF-8 bytes", LocationPlace::MAXIMUM_DETAIL_BYTES),
            });
        }
        Ok(Some(normalized.to_owned()))
    }

    pub(crate) fn validated_place_id(value: Option<&str>) -> Result<Option<String>, LocationPlacesError> {
        let Some(value) = value.filter(|value| !value.is_empty()) else {
            return Ok(None);
        };
        if value.len() > LocationPlace::MAXIMUM_PLACE_ID_BYTES {
            return Err(LocationPlacesError::InvalidValue {
                field: "placeID",
                reason: format!("must contain at most {} UTF-8 bytes", LocationPlace::MAXIMUM_PLACE_ID_BYTES),
            });
        }
        Ok(Some(value.to_owned()))
    }

    pub(crate) fn validate_coordinates(coordinates: LocationCoordinates) -> Result<(), LocationPlacesError> {
        if !coordinates.latitude.is_finite() || !(-90.0..=90.0).contains(&coordinates.latitude) {
            return Err(LocationPlacesError::InvalidValue {
                field: "latitude",
                reason: "must be finite and between -90 and 90".into(),
            });
        }
        if !coordinates.longitude.is_finite() || !(-180.0..=180.0).contains(&coordinates.longitude) {
            return Err(LocationPlacesError::InvalidValue {
                field: "longitude",
                reason: "must be finite and between -180 and 180".into(),
            });
        }
        Ok(())
    }

    pub(crate) fn validate_dates(
        created_at: OffsetDateTime,
        updated_at: OffsetDateTime,
    ) -> Result<(), LocationPlacesError> {
        if updated_at < created_at {
            return Err(LocationPlacesError::InvalidValue {
                field: "updatedAt",
                reason: "must not precede createdAt".into(),
            });
        }
        Ok(())
    }

    pub(crate) fn validate_places(places: &[SavedLocationPlace]) -> Result<(), LocationPlacesError> {
        if places.len() > LocationPlacesLimits::MAXIMUM_PLACES {
            return Err(LocationPlacesError::LimitExceeded {
                resource: "saved places",
                maximum: LocationPlacesLimits::MAXIMUM_PLACES,
            });
        }
        if places.iter().map(|place| place.id).collect::<HashSet<_>>().len() != places.len() {
            return Err(LocationPlacesError::InvalidValue {
                field: "places",
                reason: "contains duplicate identifiers".into(),
            });
        }
        for place in places {
            SavedLocationPlace::new(
                place.id,
                &place.name,
                place.detail.as_deref(),
                place.coordinates,
                place.place_id.as_deref(),
                place.pinned,
                place.last_used_at,
                place.created_at,
                place.updated_at,
            )?;
        }
        Ok(())
    }
}

pub struct LocationGeometry;

impl LocationGeometry {
    const EARTH_RADIUS_METERS: f64 = 6_371_008.8;

    pub fn distance_meters(start: LocationCoordinates, end: LocationCoordinates) -> f64 {
        let radians = std::f64::consts::PI / 180.0;
        let start_latitude = start.latitude * radians;
        let end_latitude = end.latitude * radians;
        let latitude_delta = (end.latitude - start.latitude) * radians;
        let longitude_delta = (end.longitude - start.longitude) * radians;
        let haversine = (latitude_delta / 2.0).sin() * (latitude_delta / 2.0).sin()
            + start_latitude.cos() * end_latitude.cos() * (longitude_delta / 2.0).sin() * (longitude_delta / 2.0).sin();
        Self::EARTH_RADIUS_METERS * 2.0 * haversine.sqrt().atan2((1.0 - haversine).max(0.0).sqrt())
    }
}
