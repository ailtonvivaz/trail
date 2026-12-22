use crate::location_geo_service::{LocationGeoError, LocationGeoService, LocationRoadTransport};
use crate::location_models::LocationCoordinates;
use crate::location_path_simplifier::LocationPathSimplifier;
use crate::location_place::LocationPlace;
use crate::location_places_models::{LOG, LocationPlacesError, LocationTravelMode};
use crate::location_trip_path::LocationTripPath;
use std::fmt;
use std::sync::Arc;
use trail_logging::LogValue;

#[derive(Debug, Clone, PartialEq)]
pub enum LocationTripDestination {
    /// From the app: a resolved item or a map point.
    Place(LocationPlace),
    Coordinates(LocationCoordinates),
    PlaceId(String),
    /// CLI/MCP free text: the first search hit near the origin.
    Query(String),
}

/// Why no path could be planned.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LocationTripPlanError {
    Geo(LocationGeoError),
    Places(LocationPlacesError),
}

impl fmt::Display for LocationTripPlanError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Geo(error) => error.fmt(f),
            Self::Places(error) => error.fmt(f),
        }
    }
}

impl std::error::Error for LocationTripPlanError {}

impl From<LocationGeoError> for LocationTripPlanError {
    fn from(error: LocationGeoError) -> Self {
        Self::Geo(error)
    }
}

impl From<LocationPlacesError> for LocationTripPlanError {
    fn from(error: LocationPlacesError) -> Self {
        Self::Places(error)
    }
}

/// The product rule of a trip: mode to transport, destination resolution, simplification, limits.
#[derive(Clone)]
pub struct LocationTripPlanner {
    geo: Arc<dyn LocationGeoService>,
}

impl LocationTripPlanner {
    pub fn new(geo: Arc<dyn LocationGeoService>) -> Self {
        Self { geo }
    }

    /// Car drives; walk, run and bike use walking paths (cycling has no coverage in many cities).
    pub fn transport(mode: LocationTravelMode) -> LocationRoadTransport {
        match mode {
            LocationTravelMode::Car => LocationRoadTransport::Driving,
            LocationTravelMode::Walk | LocationTravelMode::Run | LocationTravelMode::Bike => {
                LocationRoadTransport::Walking
            }
        }
    }

    /// The path to follow, or a `LocationGeoError` (`NoRoute` when the road has fewer than two
    /// points).
    pub async fn plan(
        &self,
        origin: LocationCoordinates,
        destination: LocationTripDestination,
        mode: LocationTravelMode,
    ) -> Result<LocationTripPath, LocationTripPlanError> {
        let place = self.resolve(destination, origin).await?;
        let road = self.geo.road_path(origin, &place, Self::transport(mode)).await?;
        if road.points.len() < 2 {
            return Err(LocationGeoError::NoRoute.into());
        }
        let points = LocationPathSimplifier::simplified(&road.points);
        if points.len() < 2 {
            return Err(LocationGeoError::NoRoute.into());
        }
        Ok(LocationTripPath::new(points, mode, Some(place))?)
    }

    /// Order: a place with an id is re-resolved (a raw coordinate can be unreachable while the
    /// resolver's item is traced); coordinates; id; free text.
    async fn resolve(
        &self,
        destination: LocationTripDestination,
        origin: LocationCoordinates,
    ) -> Result<LocationPlace, LocationTripPlanError> {
        match destination {
            LocationTripDestination::Place(place) => match &place.place_id {
                Some(place_id) => Ok(self.geo.resolve(place_id).await?),
                None => Ok(place),
            },
            LocationTripDestination::Coordinates(coordinates) => self.described_or_bare(coordinates).await,
            LocationTripDestination::PlaceId(place_id) => Ok(self.geo.resolve(&place_id).await?),
            LocationTripDestination::Query(text) => {
                let query = text.trim();
                if query.is_empty() {
                    return Err(LocationGeoError::PlaceNotFound.into());
                }
                let found = self.geo.search_places(query, Some(origin), 1).await?;
                found.into_iter().next().ok_or_else(|| LocationGeoError::PlaceNotFound.into())
            }
        }
    }

    /// A map point has no name: ask the resolver, and fall back to the coordinates as data (the
    /// daemon stores no localized text) when it cannot answer.
    async fn described_or_bare(
        &self,
        coordinates: LocationCoordinates,
    ) -> Result<LocationPlace, LocationTripPlanError> {
        match self.geo.describe(coordinates).await {
            Ok(Some(described)) => return Ok(described),
            Ok(None) => {}
            Err(error) => LOG.debug(
                "Could not describe the destination; using its coordinates",
                &[("cause", LogValue::error(&error))],
            ),
        }
        let name = format!("{:.5}, {:.5}", coordinates.latitude, coordinates.longitude);
        Ok(LocationPlace::new(&name, None, coordinates, None)?)
    }
}
