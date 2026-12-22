use crate::location_models::LocationCoordinates;
use crate::location_place::LocationPlace;
use crate::location_places_models::{
    LocationGeometry, LocationPlacesError, LocationPlacesLimits, LocationTravelMode, contract,
};

/// What a trip follows: the road, how fast (the mode) and where it ends. Built by the trip planner
/// from a resolver's road. Never persisted: only the destination is remembered (as a recent).
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct LocationTripPath {
    /// Simplified; `2 ... MAXIMUM_POINTS_PER_TRIP_PATH` points.
    pub points: Vec<LocationCoordinates>,
    pub mode: LocationTravelMode,
    pub destination: Option<LocationPlace>,
    pub distance_meters: f64,
}

impl LocationTripPath {
    pub fn new(
        points: Vec<LocationCoordinates>,
        mode: LocationTravelMode,
        destination: Option<LocationPlace>,
    ) -> Result<Self, LocationPlacesError> {
        if points.len() < 2 {
            return Err(LocationPlacesError::InvalidValue {
                field: "points",
                reason: "a path requires at least two points".into(),
            });
        }
        if points.len() > LocationPlacesLimits::MAXIMUM_POINTS_PER_TRIP_PATH {
            return Err(LocationPlacesError::LimitExceeded {
                resource: "path points",
                maximum: LocationPlacesLimits::MAXIMUM_POINTS_PER_TRIP_PATH,
            });
        }
        for point in &points {
            contract::validate_coordinates(*point)?;
        }
        let distance_meters = LocationGeometry::path_meters(&points);
        Ok(Self { points, mode, destination, distance_meters })
    }

    /// Metres left to travel after `distance` metres from the start, never negative.
    pub fn remaining(&self, distance: f64) -> f64 {
        (self.distance_meters - distance.max(0.0)).max(0.0)
    }
}

impl LocationGeometry {
    pub(crate) fn path_meters(points: &[LocationCoordinates]) -> f64 {
        points.windows(2).fold(0.0, |total, pair| total + Self::distance_meters(pair[0], pair[1]))
    }

    /// The point `distance` metres along `points` (clamped to the ends) and the segment it is on.
    pub(crate) fn position(
        points: &[LocationCoordinates],
        distance: f64,
    ) -> Result<(LocationCoordinates, usize), LocationPlacesError> {
        let Some(first) = points.first() else {
            return Err(LocationPlacesError::InvalidValue { field: "points", reason: "must not be empty".into() });
        };
        if points.len() <= 1 || distance <= 0.0 {
            return Ok((*first, 0));
        }
        let mut remaining = distance;
        for (index, pair) in points.windows(2).enumerate() {
            let segment = Self::distance_meters(pair[0], pair[1]);
            if remaining <= segment {
                let fraction = if segment == 0.0 { 0.0 } else { remaining / segment };
                return Ok((LocationCoordinates::between(pair[0], pair[1], fraction), index));
            }
            remaining -= segment;
        }
        Ok((points[points.len() - 1], points.len() - 2))
    }
}
