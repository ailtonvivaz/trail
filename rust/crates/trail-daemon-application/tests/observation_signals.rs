//! What a change through the daemon tells the observers of networks, screens, locations and links.

use std::sync::Arc;

use tempfile::TempDir;
use time::OffsetDateTime;
use trail_base::{DeviceId, DeviceNamespace, TrailErrorCode};
use trail_daemon_application::{DaemonApplication, DaemonApplicationConfiguration};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_location::{LocationCoordinates, LocationTripPhase, LocationTripStatus, SavedLocationPlace};
use trail_runtime::{DevicePhysicalOrientation, SessionClientKind, SessionOwnerRequest};
use trail_session::testing::{FakeIdGenerator, FakeRuntimeClock, FakeSessionAdapter};
use uuid::Uuid;

struct Fixture {
    application: Arc<DaemonApplication>,
    device_id: DeviceId,
    _directory: TempDir,
}

fn fixture() -> Fixture {
    let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "gap-topic-device").unwrap();
    let mut init =
        DeviceDescriptorInit::new(device_id.clone(), "Gap iPhone", "iOS Test", DeviceObservedState::Started, 1);
    init.boot_identity = Some("gap-topic-boot".to_owned());
    let adapter = Arc::new(FakeSessionAdapter::new(vec![DeviceDescriptor::new(init).unwrap()]));
    let mut configuration = DaemonRuntimeServiceConfiguration::new("daemon-observation-signals", vec![adapter]);
    configuration.clock = Arc::new(FakeRuntimeClock::new(1_000));
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    let directory = TempDir::new().unwrap();
    let application = DaemonApplication::new(DaemonApplicationConfiguration::new(
        DaemonRuntimeService::new(configuration).unwrap(),
        directory.path().join("data"),
        directory.path().join("cache"),
    ));
    Fixture { application, device_id, _directory: directory }
}

fn owner() -> SessionOwnerRequest {
    SessionOwnerRequest::new(
        SessionClientKind::Unknown,
        "gap-topic-test",
        "tools.location.test",
        "gap-topic-test",
        None,
    )
    .unwrap()
}

#[tokio::test]
async fn a_condition_change_through_the_daemon_signals_even_when_it_fails() {
    let fixture = fixture();
    let mut changes = fixture.application.network_condition_changes();
    // No such traffic: the clear fails, the signal still fires and the re-read drops it.
    assert!(fixture.application.clear_network_condition("missing-traffic").await.is_err());
    assert!(changes.next().await.is_some());
}

#[tokio::test]
async fn a_turn_through_the_daemon_signals_that_devices_screen_geometry_even_when_it_fails() {
    let fixture = fixture();
    let mut changes = fixture.application.observe_screen_geometry_changes(&fixture.device_id, &owner());
    // Only the signal matters here: the fake device may refuse the turn.
    let _ = fixture
        .application
        .change_device_orientation(&fixture.device_id, &owner(), DevicePhysicalOrientation::LandscapeLeft)
        .await;
    assert!(changes.next().await.is_some());
}

#[tokio::test]
async fn a_location_set_or_cleared_through_the_daemon_signals_that_device() {
    let fixture = fixture();
    let mut changes = fixture.application.observe_location_changes(&fixture.device_id, &owner());
    // Only the signal matters here: the fake device has no location tool.
    let _ = fixture.application.clear_location(&fixture.device_id, &owner()).await;
    assert!(changes.next().await.is_some());
}

#[tokio::test]
async fn a_trip_status_of_the_device_signals_its_location() {
    let fixture = fixture();
    let mut changes = fixture.application.observe_location_changes(&fixture.device_id, &owner());
    let playing = LocationTripStatus {
        phase: LocationTripPhase::Playing,
        owner_id: None,
        current_segment_index: None,
        current_coordinates: None,
        elapsed_milliseconds: 0,
        distance_meters: 0.0,
        path_distance_meters: 0.0,
        mode: None,
        effective_speed_meters_per_second: None,
        destination: None,
        path_revision: None,
        remaining_meters: 0.0,
        remaining_seconds: None,
        failure_reason: None,
        failure_description: None,
    };
    fixture.application.location_trip_states().publish(playing, &fixture.device_id);
    assert!(changes.next().await.is_some());
}

#[tokio::test]
async fn a_places_change_through_the_daemon_signals() {
    let fixture = fixture();
    let mut changes = fixture.application.location_places_changes();
    // Only the signal matters here: there is no such place.
    let _ = fixture.application.delete_location_place(Uuid::new_v4());
    assert!(changes.next().await.is_some());
}

#[tokio::test]
async fn a_pin_changes_only_the_pin_of_the_stored_place_and_an_unknown_id_is_the_callers_mistake() {
    let fixture = fixture();
    let id = Uuid::new_v4();
    let now = OffsetDateTime::from_unix_timestamp(1_800_000_000).unwrap();
    let coordinates = LocationCoordinates::new(-23.5, -46.6).unwrap();
    let place = |name, detail, place_id| {
        SavedLocationPlace::new(id, name, detail, coordinates, place_id, false, now, now, now).unwrap()
    };
    fixture.application.upsert_location_place(place("Old", None, None)).unwrap();
    // Another client renamed it after this one read the list: the pin must not bring "Old" back.
    fixture.application.upsert_location_place(place("New", Some("Detail"), Some("resolver-1"))).unwrap();

    let pinned = fixture.application.set_location_place_pinned(id, true).unwrap();

    let stored = pinned.places.iter().find(|place| place.id == id).unwrap();
    assert!(stored.pinned);
    assert_eq!(stored.name, "New");
    assert_eq!(stored.detail.as_deref(), Some("Detail"));
    assert_eq!(stored.place_id.as_deref(), Some("resolver-1"));

    let error = fixture.application.set_location_place_pinned(Uuid::new_v4(), true).unwrap_err();
    assert_eq!(error.code, TrailErrorCode::InvalidArgument);
}

#[tokio::test]
async fn a_deep_link_saved_or_deleted_through_the_daemon_signals_that_application() {
    let fixture = fixture();
    let mut changes = fixture.application.deep_link_changes("com.example.app");
    // Only the signal matters here: there is no such link.
    let _ = fixture.application.delete_saved_deep_link("com.example.app", "missing");
    assert!(changes.next().await.is_some());
}
