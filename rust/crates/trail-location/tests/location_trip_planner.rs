//! Planning a trip from a map service's answers, and simplifying its road.

use async_trait::async_trait;
use std::sync::{Arc, Mutex};
use trail_location::*;

fn at(latitude: f64, longitude: f64) -> LocationCoordinates {
    LocationCoordinates::new(latitude, longitude).unwrap()
}

/// A map service that knows one place and cannot describe a point.
#[derive(Default)]
struct Geo {
    road: Vec<LocationCoordinates>,
    asked: Mutex<Vec<String>>,
}

#[async_trait]
impl LocationGeoService for Geo {
    async fn search_places(
        &self,
        query: &str,
        _: Option<LocationCoordinates>,
        _: usize,
    ) -> Result<Vec<LocationPlace>, LocationGeoError> {
        self.asked.lock().unwrap().push(format!("search {query}"));
        Ok(Vec::new())
    }

    async fn describe(&self, _: LocationCoordinates) -> Result<Option<LocationPlace>, LocationGeoError> {
        Err(LocationGeoError::Throttled)
    }

    async fn resolve(&self, place_id: &str) -> Result<LocationPlace, LocationGeoError> {
        self.asked.lock().unwrap().push(format!("resolve {place_id}"));
        Ok(LocationPlace::new("Park", None, at(1.0, 1.0), Some(place_id)).unwrap())
    }

    async fn road_path(
        &self,
        _: LocationCoordinates,
        _: &LocationPlace,
        transport: LocationRoadTransport,
    ) -> Result<LocationRoadPath, LocationGeoError> {
        self.asked.lock().unwrap().push(format!("road {}", transport.as_str()));
        Ok(LocationRoadPath { points: self.road.clone(), distance_meters: 1.0, transport })
    }
}

#[tokio::test]
async fn a_bare_point_is_named_by_its_coordinates_and_a_place_with_an_id_is_resolved_again() {
    let geo = Arc::new(Geo { road: vec![at(0.0, 0.0), at(0.0, 0.001)], ..Geo::default() });
    let planner = LocationTripPlanner::new(geo.clone());
    let origin = at(0.0, 0.0);

    let path = planner
        .plan(origin, LocationTripDestination::Coordinates(at(-23.5, -46.6)), LocationTravelMode::Bike)
        .await
        .unwrap();
    assert_eq!(path.destination.unwrap().name, "-23.50000, -46.60000");

    let stale = LocationPlace::new("Old", None, at(2.0, 2.0), Some("id-1")).unwrap();
    let path = planner.plan(origin, LocationTripDestination::Place(stale), LocationTravelMode::Car).await.unwrap();
    assert_eq!(path.destination.unwrap().name, "Park");
    assert_eq!(*geo.asked.lock().unwrap(), ["road walking", "resolve id-1", "road driving"]);
}

#[tokio::test]
async fn no_hit_and_no_road_are_told_apart() {
    let planner = LocationTripPlanner::new(Arc::new(Geo { road: vec![at(0.0, 0.0)], ..Geo::default() }));
    let origin = at(0.0, 0.0);
    let plan = |destination| planner.plan(origin, destination, LocationTravelMode::Walk);
    for text in ["  ", "nowhere"] {
        assert_eq!(
            plan(LocationTripDestination::Query(text.into())).await,
            Err(LocationTripPlanError::Geo(LocationGeoError::PlaceNotFound))
        );
    }
    assert_eq!(
        plan(LocationTripDestination::PlaceId("id".into())).await,
        Err(LocationTripPlanError::Geo(LocationGeoError::NoRoute))
    );
}

#[test]
fn simplifying_keeps_the_ends_and_the_bends_within_the_cap() {
    let straight: Vec<_> = (0..10).map(|step| at(0.0, f64::from(step) * 0.0001)).collect();
    assert_eq!(LocationPathSimplifier::simplified(&straight), [straight[0], straight[9]]);

    let zigzag: Vec<_> = (0..101).map(|step| at(f64::from(step % 2) * 0.001, f64::from(step) * 0.001)).collect();
    let kept = LocationPathSimplifier::simplified_with(&zigzag, 2.0, 10);
    assert!(kept.len() <= 10);
    assert_eq!((kept[0], kept[kept.len() - 1]), (zigzag[0], zigzag[100]));
}
