use crate::location_models::LocationCoordinates;
use crate::location_place::LocationPlace;
use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use std::fmt;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum LocationRoadTransport {
    Driving,
    Walking,
}

impl LocationRoadTransport {
    pub const ALL: [Self; 2] = [Self::Driving, Self::Walking];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Driving => "driving",
            Self::Walking => "walking",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

/// A road as the resolver returned it, before Trail simplifies it.
#[derive(Debug, Clone, PartialEq)]
pub struct LocationRoadPath {
    /// At least 2, as the resolver returned them.
    pub points: Vec<LocationCoordinates>,
    pub distance_meters: f64,
    pub transport: LocationRoadTransport,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum LocationGeoError {
    NoRoute,
    PlaceNotFound,
    Throttled,
    Unavailable { reason: String },
}

impl fmt::Display for LocationGeoError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NoRoute => f.write_str("No road connects the origin to the destination."),
            Self::PlaceNotFound => f.write_str("The place was not found."),
            Self::Throttled => f.write_str("The map service is throttling requests."),
            Self::Unavailable { reason } => write!(f, "The map service is unavailable: {reason}"),
        }
    }
}

impl std::error::Error for LocationGeoError {}

/// Place search, address lookup and road routing behind one contract, so the CLI, MCP and the app
/// get the same road for the same request. A host with a map service implements it; a daemon
/// without one reports `capability_unavailable`.
#[async_trait]
pub trait LocationGeoService: Send + Sync {
    async fn search_places(
        &self,
        query: &str,
        near: Option<LocationCoordinates>,
        limit: usize,
    ) -> Result<Vec<LocationPlace>, LocationGeoError>;

    async fn describe(&self, coordinates: LocationCoordinates) -> Result<Option<LocationPlace>, LocationGeoError>;

    async fn resolve(&self, place_id: &str) -> Result<LocationPlace, LocationGeoError>;

    async fn road_path(
        &self,
        origin: LocationCoordinates,
        destination: &LocationPlace,
        transport: LocationRoadTransport,
    ) -> Result<LocationRoadPath, LocationGeoError>;
}
