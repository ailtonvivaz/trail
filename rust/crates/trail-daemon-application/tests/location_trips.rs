//! The daemon side of the Location trip: search through the injected geo service, the road a
//! client draws, and the last action winning over one still in flight.

use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use tokio::sync::watch;
use trail_base::{Capabilities, CapabilityRequest, DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_application::{DaemonApplication, DaemonApplicationConfiguration};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_daemon_services::{DaemonLocationTripControl, DaemonLocationTripPathState};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_location::{
    LocationCoordinates, LocationGeoError, LocationGeoService, LocationPlace, LocationRoadPath, LocationRoadTransport,
    LocationSessionAccess, LocationToolProvider, LocationTravelMode, LocationTripDestination, LocationTripPhase,
    LocationTripStatus,
};
use trail_runtime::{SessionClientKind, SessionOwnerRequest};
use trail_session::testing::{FakeIdGenerator, FakeSessionAdapter};
use trail_tools::{ToolCapabilityAvailability, ToolProvider, ToolSessionContext};

/// A map service the test scripts: what a search finds, how it fails, and roads of two points.
#[derive(Default)]
struct FakeGeo {
    places: Vec<LocationPlace>,
    failure: Option<LocationGeoError>,
    roads: bool,
    /// Holds every address lookup until the test opens it.
    describe_gate: Option<Gate>,
    requests: Mutex<Vec<(String, Option<LocationCoordinates>, usize)>>,
}

#[async_trait]
impl LocationGeoService for FakeGeo {
    async fn search_places(
        &self,
        query: &str,
        near: Option<LocationCoordinates>,
        limit: usize,
    ) -> Result<Vec<LocationPlace>, LocationGeoError> {
        self.requests.lock().unwrap().push((query.to_owned(), near, limit));
        match &self.failure {
            Some(failure) => Err(failure.clone()),
            None => Ok(self.places.clone()),
        }
    }

    async fn describe(&self, _: LocationCoordinates) -> Result<Option<LocationPlace>, LocationGeoError> {
        if let Some(gate) = &self.describe_gate {
            gate.pass().await;
        }
        Ok(None)
    }

    async fn resolve(&self, _: &str) -> Result<LocationPlace, LocationGeoError> {
        Err(LocationGeoError::PlaceNotFound)
    }

    async fn road_path(
        &self,
        origin: LocationCoordinates,
        destination: &LocationPlace,
        transport: LocationRoadTransport,
    ) -> Result<LocationRoadPath, LocationGeoError> {
        if !self.roads {
            return Err(LocationGeoError::NoRoute);
        }
        Ok(LocationRoadPath { points: vec![origin, destination.coordinates], distance_meters: 1_500.0, transport })
    }
}

/// Holds whoever passes while armed; the test waits for them and lets them go.
#[derive(Clone, Default)]
struct Gate {
    armed: Arc<watch::Sender<bool>>,
    held: Arc<watch::Sender<bool>>,
}

impl Gate {
    fn armed() -> Self {
        let gate = Self::default();
        gate.armed.send_replace(true);
        gate
    }

    async fn pass(&self) {
        if !*self.armed.borrow() {
            return;
        }
        self.held.send_replace(true);
        self.armed.subscribe().wait_for(|armed| !*armed).await.unwrap();
    }

    async fn wait_until_held(&self) {
        self.held.subscribe().wait_for(|held| *held).await.unwrap();
    }

    fn open(&self) {
        self.armed.send_replace(false);
    }
}

/// The Simulator's location, with a gate the test arms to hold a set on the device.
#[derive(Default)]
struct Simulator {
    gate: Gate,
    applied: Mutex<Vec<LocationCoordinates>>,
}

impl Capabilities for Simulator {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn LocationToolProvider>(|| self);
    }
}

#[async_trait]
impl ToolProvider for Simulator {
    fn provider_id(&self) -> &str {
        "fake-ios-location"
    }

    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosSimulator
    }

    async fn capabilities(&self, _: &ToolSessionContext) -> TrailResult<Vec<ToolCapabilityAvailability>> {
        Ok(Vec::new())
    }
}

#[async_trait]
impl LocationToolProvider for Simulator {
    fn provider_id(&self) -> &str {
        "fake-ios-location"
    }

    async fn set_location(
        &self,
        coordinates: LocationCoordinates,
        _: &Arc<dyn LocationSessionAccess>,
    ) -> TrailResult<()> {
        self.gate.pass().await;
        self.applied.lock().unwrap().push(coordinates);
        Ok(())
    }

    async fn clear_location(&self, _: &Arc<dyn LocationSessionAccess>) -> TrailResult<()> {
        Ok(())
    }
}

struct Fixture {
    device_id: DeviceId,
    application: Arc<DaemonApplication>,
    _directory: tempfile::TempDir,
}

impl Fixture {
    fn new(geo: Option<Arc<FakeGeo>>, tools: Vec<Arc<dyn ToolProvider>>) -> Self {
        let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "device").unwrap();
        let mut device =
            DeviceDescriptorInit::new(device_id.clone(), "Trip iPhone", "iOS", DeviceObservedState::Started, 1);
        device.boot_identity = Some("boot-trip".to_owned());
        let adapter = Arc::new(FakeSessionAdapter::new(vec![DeviceDescriptor::new(device).unwrap()]));
        let mut configuration = DaemonRuntimeServiceConfiguration::new("daemon-boot", vec![adapter]);
        configuration.id_generator = Arc::new(FakeIdGenerator::new());
        configuration.tool_providers = tools;
        let runtime = DaemonRuntimeService::new(configuration).unwrap();
        let directory = tempfile::tempdir().unwrap();
        let mut configuration =
            DaemonApplicationConfiguration::new(runtime, directory.path().join("data"), directory.path().join("cache"));
        if let Some(geo) = geo {
            configuration.location_geo = geo;
        }
        let application = DaemonApplication::new(configuration);
        Self { device_id, application, _directory: directory }
    }

    async fn search(&self, query: &str, limit: i64) -> TrailResult<Vec<LocationPlace>> {
        self.application.search_location_places(query, None, limit, &owner()).await
    }

    fn trip_phase(&self) -> Option<LocationTripPhase> {
        self.application.location_trip_states().latest(&self.device_id).map(|status| status.phase)
    }
}

fn owner() -> SessionOwnerRequest {
    SessionOwnerRequest::new(
        SessionClientKind::Unknown,
        "location-trip-test",
        "tools.location.test",
        "location-trip-test",
        None,
    )
    .unwrap()
}

fn point(latitude: f64, longitude: f64) -> LocationCoordinates {
    LocationCoordinates::new(latitude, longitude).unwrap()
}

fn reason(error: &TrailError) -> Option<&str> {
    error.detail_value("reason")
}

fn routing() -> LocationTripStatus {
    serde_json::from_value(serde_json::json!({
        "phase": "routing",
        "mode": "car",
        "elapsedMilliseconds": 0,
        "distanceMeters": 0.0,
        "pathDistanceMeters": 0.0,
        "remainingMeters": 0.0,
    }))
    .unwrap()
}

#[tokio::test]
async fn search_trims_the_query_clamps_the_limit_and_returns_the_geo_services_places() {
    let place = LocationPlace::new("Congonhas", None, point(-23.626, -46.656), Some("geo-1")).unwrap();
    let geo = Arc::new(FakeGeo { places: vec![place.clone()], ..Default::default() });
    let fixture = Fixture::new(Some(geo.clone()), Vec::new());
    assert_eq!(fixture.search("  airport  ", 99).await.unwrap(), [place]);
    assert_eq!(*geo.requests.lock().unwrap(), [("airport".to_owned(), None, 10)]);
}

#[tokio::test]
async fn an_empty_query_is_refused_before_the_geo_service() {
    let geo = Arc::new(FakeGeo::default());
    let fixture = Fixture::new(Some(geo.clone()), Vec::new());
    let error = fixture.search("   ", 5).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    assert!(geo.requests.lock().unwrap().is_empty());
}

#[tokio::test]
async fn a_host_with_no_geo_service_answers_that_it_is_unavailable() {
    let error = Fixture::new(None, Vec::new()).search("airport", 5).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(reason(&error), Some("location_geo_unavailable"));
}

#[tokio::test]
async fn a_throttled_map_service_is_retryable_with_its_own_reason() {
    let geo = Arc::new(FakeGeo { failure: Some(LocationGeoError::Throttled), ..Default::default() });
    let error = Fixture::new(Some(geo), Vec::new()).search("airport", 5).await.unwrap_err();
    assert!(error.retryable);
    assert_eq!(reason(&error), Some("location_geo_throttled"));
}

#[tokio::test]
async fn stop_without_a_trip_is_refused_and_with_a_road_being_traced_ends_the_routing() {
    let fixture = Fixture::new(None, Vec::new());
    let stop = || fixture.application.control_location_trip(&fixture.device_id, DaemonLocationTripControl::Stop);
    assert_eq!(stop().await.unwrap_err().code, TrailErrorCode::InvalidArgument);

    fixture.application.location_trip_states().publish(routing(), &fixture.device_id);
    let status = stop().await.unwrap();
    assert_eq!(status.phase, LocationTripPhase::Stopped);
    assert_eq!(status.mode, Some(LocationTravelMode::Car));
    assert_eq!(fixture.trip_phase(), Some(LocationTripPhase::Stopped));
}

#[tokio::test]
async fn a_teleport_still_describing_its_point_is_superseded_and_never_applies() {
    let gate = Gate::armed();
    let geo = Arc::new(FakeGeo { describe_gate: Some(gate.clone()), ..Default::default() });
    let simulator = Arc::new(Simulator::default());
    let fixture = Fixture::new(Some(geo), vec![simulator.clone()]);
    let (application, device) = (fixture.application.clone(), fixture.device_id.clone());
    let teleport =
        tokio::spawn(async move { application.set_location(&device, point(-23.55, -46.63), None, &owner()).await });
    gate.wait_until_held().await;
    fixture.application.clear_location(&fixture.device_id, &owner()).await.unwrap();
    gate.open();

    let error = teleport.await.unwrap().unwrap_err();
    assert_eq!(reason(&error), Some("location_superseded"));
    assert!(simulator.applied.lock().unwrap().is_empty());
}

#[tokio::test]
async fn a_teleport_while_a_trips_first_step_is_on_the_device_wins() {
    let geo = Arc::new(FakeGeo { roads: true, ..Default::default() });
    let simulator = Arc::new(Simulator::default());
    let fixture = Fixture::new(Some(geo), vec![simulator.clone()]);
    let (origin, destination, teleport_point) = (point(-23.55, -46.63), point(-23.56, -46.65), point(-22.90, -43.17));
    let application = fixture.application.clone();
    application.set_location(&fixture.device_id, origin, None, &owner()).await.unwrap();

    simulator.gate.armed.send_replace(true);
    let (tripping, device) = (application.clone(), fixture.device_id.clone());
    let trip = tokio::spawn(async move {
        let destination = LocationTripDestination::Coordinates(destination);
        tripping.start_location_trip(&device, destination, LocationTravelMode::Car, &owner()).await
    });
    simulator.gate.wait_until_held().await;
    let trip_epoch = application.location_action_epoch(&fixture.device_id);
    let (teleporting, device) = (application.clone(), fixture.device_id.clone());
    let teleport = tokio::spawn(async move { teleporting.set_location(&device, teleport_point, None, &owner()).await });
    // The teleport moves the epoch at once, then waits for the open (it holds the lease).
    while application.location_action_epoch(&fixture.device_id) == trip_epoch {
        tokio::task::yield_now().await;
    }
    simulator.gate.open();

    let error = trip.await.unwrap().unwrap_err();
    teleport.await.unwrap().unwrap();
    assert_eq!(reason(&error), Some("location_superseded"));
    assert!(!matches!(fixture.trip_phase(), Some(LocationTripPhase::Playing | LocationTripPhase::Failed)));
    assert_eq!(simulator.applied.lock().unwrap().last(), Some(&teleport_point));
    let current = application.current_location(&fixture.device_id, &owner()).await.unwrap();
    assert_eq!(current.state.coordinates(), Some(teleport_point));
}

#[tokio::test]
async fn stopping_a_device_empties_its_road() {
    let fixture = Fixture::new(None, Vec::new());
    let road = DaemonLocationTripPathState {
        path_revision: 1,
        points: vec![point(-23.55, -46.63), point(-23.56, -46.64)],
        destination: None,
    };
    let board = fixture.application.location_trip_path_board();
    board.publish(road.clone(), &fixture.device_id);
    assert_eq!(board.latest(&fixture.device_id), Some(road));

    fixture.application.stop_device(&fixture.device_id).await.unwrap();
    assert_eq!(board.latest(&fixture.device_id), Some(DaemonLocationTripPathState::EMPTY));
}
