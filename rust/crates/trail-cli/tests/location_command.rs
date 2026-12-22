//! `trail location set`, `clear` and `trip`.

#[macro_use]
mod support;

use std::sync::Mutex;

use async_trait::async_trait;
use support::{Harness, locked, run};
use trail_cli::environment::{DaemonEnvironment, LocationEnvironment};
use trail_client::{TrailCallConfirmation, TrailClientResult};
use trail_client_models::{
    DeviceDescriptor, DeviceEnvironment, DeviceList, DeviceObservedState, DevicePlatform, LocationCoordinates,
    LocationMutation, LocationMutationResult, LocationPlace, LocationTravelMode, LocationTripDestination,
    LocationTripPhase, LocationTripStatus, ResponseMetadata, SessionReadiness, TrailProtocolVersion,
};

const DEVICE: &str = "ios-simulator:LOCATION";

#[derive(Default)]
struct Fake {
    harness: Harness,
    confirmations: Mutex<Vec<bool>>,
}

impl Fake {
    fn new() -> Self {
        Self { harness: Harness::new().with_variable("TRAIL_DEVICE", DEVICE), ..Self::default() }
    }

    /// No default device: the trip cases name it on the command line.
    fn without_device() -> Self {
        Self { harness: Harness::new(), ..Self::default() }
    }
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

fn metadata(correlation_id: &str) -> ResponseMetadata {
    ResponseMetadata { protocol_version: TrailProtocolVersion::CURRENT, correlation_id: correlation_id.to_owned() }
}

fn mutation(
    device_id: &str,
    mutation: LocationMutation,
    coordinates: Option<LocationCoordinates>,
) -> LocationMutationResult {
    LocationMutationResult {
        device_id: device_id.to_owned(),
        session_id: "session-location".to_owned(),
        generation: 1,
        mutation,
        coordinates,
        metadata: metadata("corr-location"),
    }
}

fn playing() -> LocationTripStatus {
    LocationTripStatus {
        device_id: "ios-simulator:canonical".to_owned(),
        phase: LocationTripPhase::Playing,
        current_segment_index: None,
        current_coordinates: None,
        elapsed_milliseconds: 0,
        distance_meters: 0.0,
        path_distance_meters: 100.0,
        remaining_meters: 100.0,
        remaining_seconds: None,
        fraction_completed: 0.0,
        mode: Some(LocationTravelMode::Walk),
        effective_speed_meters_per_second: None,
        destination: None,
        path_revision: None,
        failure_reason: None,
        failure_description: None,
        metadata: metadata("trip"),
    }
}

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn devices(&self) -> TrailClientResult<DeviceList> {
        self.harness.record("devices");
        Ok(DeviceList {
            devices: vec![DeviceDescriptor {
                device_id: DEVICE.to_owned(),
                reference: DEVICE.to_owned(),
                platform: DevicePlatform::Ios,
                environment: DeviceEnvironment::Simulator,
                name: "Location Simulator".to_owned(),
                runtime: "iOS 27.2".to_owned(),
                hardware_model: None,
                model_name: None,
                manufacturer: None,
                observed_state: DeviceObservedState::Started,
                boot_identity: Some("boot-location".to_owned()),
                session_readiness: SessionReadiness::Ready,
                diagnostic: None,
                screen_reader: None,
                physical_connection: None,
                observed_monotonic_nanoseconds: 1,
                holder: None,
                presence: None,
                is_known: false,
                last_seen_milliseconds: None,
                last_transport: None,
                display_state: None,
                usage: None,
            }],
            diagnostics: Vec::new(),
            not_configured: Vec::new(),
            configuration_required: false,
            metadata: metadata("corr-location"),
        })
    }

    async fn set_location(
        &self,
        device_id: &str,
        latitude: f64,
        longitude: f64,
        _place: Option<LocationPlace>,
    ) -> TrailClientResult<LocationMutationResult> {
        locked(&self.confirmations).push(TrailCallConfirmation::is_confirmed());
        self.harness.record(format!("set:{device_id}:{latitude},{longitude}"));
        let coordinates = LocationCoordinates::new(latitude, longitude)?;
        Ok(mutation(device_id, LocationMutation::Set, Some(coordinates)))
    }

    async fn clear_location(&self, device_id: &str) -> TrailClientResult<LocationMutationResult> {
        self.harness.record(format!("clear:{device_id}"));
        Ok(mutation(device_id, LocationMutation::Clear, None))
    }
}

#[async_trait]
impl LocationEnvironment for Fake {
    async fn start_trip(
        &self,
        _device_id: &str,
        destination: LocationTripDestination,
        mode: trail_api::LocationTravelMode,
    ) -> TrailClientResult<LocationTripStatus> {
        let kind = match destination {
            LocationTripDestination::Coordinates(_) => "coordinates",
            LocationTripDestination::Query(_) => "query",
            LocationTripDestination::PlaceId(_) => "placeID",
            LocationTripDestination::Place(_) => "place",
        };
        self.harness.record(format!("{kind} {mode:?}"));
        Ok(playing())
    }

    async fn control_trip(
        &self,
        device_id: &str,
        action: trail_api::LocationTripControlAction,
        mode: Option<trail_api::LocationTravelMode>,
    ) -> TrailClientResult<LocationTripStatus> {
        self.harness.record(format!("{device_id} {action:?} {mode:?}"));
        Ok(playing())
    }
}

const SET: [&str; 6] = ["location", "set", "--latitude", "-23.55052", "--longitude", "-46.633308"];

#[tokio::test]
async fn location_set_and_clear_use_shared_device_selection_and_typed_arguments() {
    let fake = Fake::new();
    assert_eq!(run(&fake, &SET).await, 0, "{}", fake.harness.errors());
    assert_eq!(run(&fake, &["location", "clear", "--json"]).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), [format!("set:{DEVICE}:-23.55052,-46.633308"), format!("clear:{DEVICE}")]);
    let output = fake.harness.output();
    for expected in ["Location set to -23.55052,-46.633308", "\"command\":\"location clear\""] {
        assert!(output.contains(expected), "{expected}: {output}");
    }
    assert_eq!(fake.harness.errors(), "");
}

#[tokio::test]
async fn confirm_reaches_the_set_call_as_the_call_confirmation_and_without_it_the_call_is_unconfirmed() {
    let fake = Fake::new();
    assert_eq!(run(&fake, &SET).await, 0, "{}", fake.harness.errors());
    let mut confirmed = SET.to_vec();
    confirmed.push("--confirm");
    assert_eq!(run(&fake, &confirmed).await, 0, "{}", fake.harness.errors());
    assert_eq!(*locked(&fake.confirmations), [false, true]);
}

#[tokio::test]
async fn invalid_coordinates_fail_before_device_discovery() {
    let fake = Fake::new();
    let arguments = ["location", "set", "--latitude", "91", "--longitude", "0", "--json"];
    assert_ne!(run(&fake, &arguments).await, 0);
    assert_eq!(fake.harness.calls(), Vec::<String>::new());
    assert!(fake.harness.output().contains("invalid_argument"));
}

#[tokio::test]
async fn trip_configure_forwards_the_action_and_the_mode() {
    let fake = Fake::without_device();
    let arguments = ["location", "trip", "configure", "--mode", "walk", "--device", "7639"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), ["7639 Configure Some(Walk)"]);
}

#[tokio::test]
async fn trip_start_reads_coordinates_text_or_place_id_as_the_mcp_tool_does() {
    let cases: [(&[&str], &str); 5] = [
        (&["48.85,2.35"], "coordinates Car"),
        (&["-23.55,-46.63"], "coordinates Car"),
        (&["Ibirapuera Park"], "query Car"),
        (&["11111111-2222-3333-4444-555555555555"], "query Car"),
        (&["--place-id", "I123"], "placeID Car"),
    ];
    for (destination, expected) in cases {
        let fake = Fake::without_device();
        let mut arguments = vec!["location", "trip", "start"];
        arguments.extend_from_slice(destination);
        arguments.extend(["--mode", "car", "--device", "7639", "--confirm"]);
        assert_eq!(run(&fake, &arguments).await, 0, "{arguments:?}: {}", fake.harness.errors());
        assert_eq!(fake.harness.calls(), [expected], "{arguments:?}");
    }
}

#[tokio::test]
async fn trip_start_needs_exactly_one_destination() {
    for extra in [&[][..], &["Park", "--place-id", "I123"]] {
        let fake = Fake::without_device();
        let mut arguments = vec!["location", "trip", "start"];
        arguments.extend_from_slice(extra);
        arguments.extend(["--mode", "car", "--device", "7639", "--confirm"]);
        assert_ne!(run(&fake, &arguments).await, 0, "{arguments:?}");
        assert_eq!(fake.harness.calls(), Vec::<String>::new(), "{arguments:?}");
    }
}
