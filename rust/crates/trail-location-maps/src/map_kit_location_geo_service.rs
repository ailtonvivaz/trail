//! `LocationGeoService` over MapKit. It works in a process with no UI, as long as the process
//! serves its main queue: every MapKit call is made and answered there.

use std::future::Future;
use std::time::Duration;

use async_trait::async_trait;
use objc2_core_location::CLError;
use objc2_map_kit::MKErrorCode;
use trail_location::{
    LocationCoordinates, LocationGeoError, LocationGeoService, LocationPlace, LocationRoadPath, LocationRoadTransport,
};
use trail_logging::{Area, LogValue, Logger};

use crate::native::map_kit;

pub(crate) static LOG: Logger = Logger::new(Area::Tools, "location-mapkit");

/// Which framework an error came from.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ErrorFramework {
    MapKit,
    CoreLocation,
    Other,
}

/// Only core value types leave the service. Dropping a call's future cancels it.
#[derive(Debug, Clone, Copy)]
pub struct MapKitLocationGeoService {
    timeout: Duration,
}

impl MapKitLocationGeoService {
    pub const DEFAULT_TIMEOUT: Duration = Duration::from_secs(10);

    pub fn new() -> Self {
        Self::with_timeout(Self::DEFAULT_TIMEOUT)
    }

    pub fn with_timeout(timeout: Duration) -> Self {
        Self { timeout }
    }

    /// Gives up after the timeout, dropping the work, which cancels it.
    async fn bounded<Value>(
        &self,
        operation: &'static str,
        work: impl Future<Output = Result<Value, LocationGeoError>>,
    ) -> Result<Value, LocationGeoError> {
        tokio::time::timeout(self.timeout, work).await.unwrap_or_else(|_| {
            LOG.debug("MapKit call timed out", &[("operation", LogValue::public(operation))]);
            Err(LocationGeoError::Unavailable { reason: format!("MapKit {operation} timed out.") })
        })
    }
}

impl Default for MapKitLocationGeoService {
    fn default() -> Self {
        Self::new()
    }
}

#[async_trait]
impl LocationGeoService for MapKitLocationGeoService {
    async fn search_places(
        &self,
        query: &str,
        near: Option<LocationCoordinates>,
        limit: usize,
    ) -> Result<Vec<LocationPlace>, LocationGeoError> {
        let trimmed = query.trim();
        if trimmed.is_empty() || limit == 0 {
            return Ok(Vec::new());
        }
        self.bounded("search", map_kit::search(trimmed.to_owned(), near, limit)).await
    }

    async fn describe(&self, coordinates: LocationCoordinates) -> Result<Option<LocationPlace>, LocationGeoError> {
        self.bounded("describe", map_kit::describe(coordinates)).await
    }

    async fn resolve(&self, place_id: &str) -> Result<LocationPlace, LocationGeoError> {
        self.bounded("resolve", map_kit::resolve(place_id.to_owned())).await
    }

    async fn road_path(
        &self,
        origin: LocationCoordinates,
        destination: &LocationPlace,
        transport: LocationRoadTransport,
    ) -> Result<LocationRoadPath, LocationGeoError> {
        self.bounded("directions", map_kit::directions(origin, destination.coordinates, transport)).await
    }
}

/// What a framework's error means to a caller.
pub(crate) fn mapped(
    framework: ErrorFramework,
    code: isize,
    description: String,
    operation: &'static str,
) -> LocationGeoError {
    match framework {
        ErrorFramework::MapKit if code == MKErrorCode::DirectionsNotFound.0 as isize => {
            return LocationGeoError::NoRoute;
        }
        ErrorFramework::MapKit if code == MKErrorCode::PlacemarkNotFound.0 as isize => {
            return LocationGeoError::PlaceNotFound;
        }
        ErrorFramework::MapKit if code == MKErrorCode::LoadingThrottled.0 as isize => {
            return LocationGeoError::Throttled;
        }
        ErrorFramework::CoreLocation if code == CLError::GeocodeFoundNoResult.0 => {
            return LocationGeoError::PlaceNotFound;
        }
        ErrorFramework::CoreLocation if code == CLError::Network.0 => {
            return LocationGeoError::Unavailable { reason: "No network.".to_owned() };
        }
        _ => {}
    }
    LOG.debug(
        "MapKit call failed",
        &[
            ("operation", LogValue::public(operation)),
            ("error.code", LogValue::public(code)),
            ("error", LogValue::private(&description)),
        ],
    );
    LocationGeoError::Unavailable { reason: description }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn framework_errors_become_the_geo_errors() {
        let map = |framework, code| mapped(framework, code, "Broken.".to_owned(), "search");
        let broken = LocationGeoError::Unavailable { reason: "Broken.".to_owned() };

        assert_eq!(map(ErrorFramework::MapKit, 5), LocationGeoError::NoRoute);
        assert_eq!(map(ErrorFramework::MapKit, 4), LocationGeoError::PlaceNotFound);
        assert_eq!(map(ErrorFramework::MapKit, 3), LocationGeoError::Throttled);
        assert_eq!(map(ErrorFramework::MapKit, 2), broken);
        assert_eq!(map(ErrorFramework::CoreLocation, 8), LocationGeoError::PlaceNotFound);
        assert_eq!(
            map(ErrorFramework::CoreLocation, 2),
            LocationGeoError::Unavailable { reason: "No network.".to_owned() }
        );
        assert_eq!(map(ErrorFramework::Other, 5), broken);
    }

    #[tokio::test]
    async fn a_blank_query_or_no_room_asks_nothing() {
        let service = MapKitLocationGeoService::new();

        assert_eq!(service.search_places("  \n", None, 5).await, Ok(Vec::new()));
        assert_eq!(service.search_places("Example Square", None, 0).await, Ok(Vec::new()));
    }

    // A test process never serves its main queue, so no call is ever answered.
    #[tokio::test(start_paused = true)]
    async fn an_unanswered_call_times_out() {
        let service = MapKitLocationGeoService::new();

        assert_eq!(
            service.search_places("Example Square", None, 1).await,
            Err(LocationGeoError::Unavailable { reason: "MapKit search timed out.".to_owned() })
        );
    }
}
