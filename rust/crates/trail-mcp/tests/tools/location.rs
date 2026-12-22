//! `get_location`, `set_location`, the saved places and `control_location_trip`.

use std::collections::BTreeSet;
use std::sync::Arc;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_api as api;
use trail_client::TrailClientResult;
use trail_client_models::*;
use trail_mcp::client::TrailMcpClient;
use trail_mcp::schema::DIALECT;
use uuid::Uuid;

use crate::daemon::tool;
use crate::more_support::{Log, Session, branches, property_names, response_metadata, route, set};
use crate::schema::violations;

const DEVICE: &str = "ios-simulator:location-device";
const ENVIRONMENT_DEVICE: &str = "ios-simulator:location-environment";
const PLACE: &str = "11111111-2222-3333-4444-555555555555";
const TOOLS: [&str; 5] =
    ["get_location", "set_location", "save_location_place", "delete_location_place", "control_location_trip"];

#[derive(Debug, Clone, PartialEq)]
enum Invocation {
    Set(String, f64, f64, Option<LocationPlace>),
    Clear(String),
    Current(String),
    Places,
    Save(Option<Uuid>, String, Option<String>, LocationCoordinates, Option<String>, Option<bool>),
    Delete(Uuid),
    Search(String, Option<String>, Option<i64>),
    Pin(Uuid, bool),
    Start(String, LocationTripDestination, api::LocationTravelMode),
    Trip(String),
    Control(String, api::LocationTripControlAction, Option<api::LocationTravelMode>),
}

#[derive(Default)]
struct Client {
    log: Log<Invocation>,
}

fn at(latitude: f64, longitude: f64) -> LocationCoordinates {
    LocationCoordinates::new(latitude, longitude).unwrap()
}

fn metadata() -> ResponseMetadata {
    response_metadata("mcp-location-test")
}

fn set_result() -> LocationMutationResult {
    LocationMutationResult {
        device_id: DEVICE.into(),
        session_id: "session-location".into(),
        generation: 4,
        mutation: LocationMutation::Set,
        coordinates: Some(at(-23.5505, -46.6333)),
        metadata: metadata(),
    }
}

fn clear_result() -> LocationMutationResult {
    LocationMutationResult {
        device_id: ENVIRONMENT_DEVICE.into(),
        mutation: LocationMutation::Clear,
        coordinates: None,
        ..set_result()
    }
}

fn library() -> LocationPlacesSnapshot {
    // 2026-10-28T12:00:00Z
    let created = Timestamp::from_unix_seconds(1_793_188_800).unwrap();
    LocationPlacesSnapshot {
        places: vec![SavedLocationPlace {
            id: Uuid::try_parse(PLACE).unwrap(),
            name: "Home".into(),
            detail: None,
            coordinates: at(-23.5, -46.6),
            place_id: None,
            pinned: false,
            last_used_at: created,
            created_at: created,
            updated_at: created,
        }],
        metadata: metadata(),
    }
}

fn trip(device_id: &str) -> LocationTripStatus {
    LocationTripStatus {
        device_id: device_id.into(),
        phase: LocationTripPhase::Playing,
        current_segment_index: Some(0),
        current_coordinates: Some(at(-23.55, -46.65)),
        elapsed_milliseconds: 1_200,
        distance_meters: 300.0,
        path_distance_meters: 14_800.0,
        remaining_meters: 14_500.0,
        remaining_seconds: Some(580.0),
        fraction_completed: 0.02,
        mode: Some(LocationTravelMode::Bike),
        effective_speed_meters_per_second: Some(25.0),
        destination: Some(LocationPlace {
            name: "Home".into(),
            detail: None,
            coordinates: at(-23.6, -46.7),
            place_id: None,
        }),
        path_revision: Some(3),
        failure_reason: None,
        failure_description: None,
        metadata: metadata(),
    }
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn set_location(
        &self,
        device_id: &str,
        latitude: f64,
        longitude: f64,
        place: Option<&LocationPlace>,
    ) -> TrailClientResult<LocationMutationResult> {
        self.log.push(Invocation::Set(device_id.into(), latitude, longitude, place.cloned()));
        Ok(set_result())
    }

    async fn clear_location(&self, device_id: &str) -> TrailClientResult<LocationMutationResult> {
        self.log.push(Invocation::Clear(device_id.into()));
        Ok(clear_result())
    }

    async fn current_location(&self, device_id: &str) -> TrailClientResult<LocationReadbackResult> {
        self.log.push(Invocation::Current(device_id.into()));
        Ok(LocationReadbackResult {
            device_id: device_id.into(),
            session_id: "session-location".into(),
            generation: 4,
            state: LocationAppliedState::Set {
                coordinates: at(-23.5, -46.6),
                provenance: LocationAppliedProvenance::Trip,
                revision: 9,
            },
            place: None,
            metadata: metadata(),
        })
    }

    async fn location_places(&self) -> TrailClientResult<LocationPlacesSnapshot> {
        self.log.push(Invocation::Places);
        Ok(library())
    }

    async fn save_location_place(
        &self,
        id: Option<Uuid>,
        name: &str,
        detail: Option<&str>,
        coordinates: LocationCoordinates,
        place_id: Option<&str>,
        pinned: Option<bool>,
    ) -> TrailClientResult<LocationPlacesSnapshot> {
        self.log.push(Invocation::Save(
            id,
            name.into(),
            detail.map(str::to_owned),
            coordinates,
            place_id.map(str::to_owned),
            pinned,
        ));
        Ok(library())
    }

    async fn set_location_place_pinned(&self, id: Uuid, pinned: bool) -> TrailClientResult<LocationPlacesSnapshot> {
        self.log.push(Invocation::Pin(id, pinned));
        Ok(library())
    }

    async fn search_location_places(
        &self,
        query: &str,
        device_id: Option<&str>,
        limit: Option<i64>,
    ) -> TrailClientResult<LocationSearchResult> {
        self.log.push(Invocation::Search(query.into(), device_id.map(str::to_owned), limit));
        Ok(LocationSearchResult {
            places: vec![LocationPlace {
                name: "Parque Ibirapuera".into(),
                detail: Some("Sao Paulo".into()),
                coordinates: at(-23.58, -46.66),
                place_id: Some("I123".into()),
            }],
            metadata: metadata(),
        })
    }

    async fn delete_location_place(&self, id: Uuid) -> TrailClientResult<LocationPlacesSnapshot> {
        self.log.push(Invocation::Delete(id));
        Ok(library())
    }

    async fn start_location_trip(
        &self,
        device_id: &str,
        destination: &LocationTripDestination,
        mode: api::LocationTravelMode,
    ) -> TrailClientResult<LocationTripStatus> {
        self.log.push(Invocation::Start(device_id.into(), destination.clone(), mode));
        Ok(trip(device_id))
    }

    async fn location_trip(&self, device_id: &str) -> TrailClientResult<LocationTripStatus> {
        self.log.push(Invocation::Trip(device_id.into()));
        Ok(trip(device_id))
    }

    async fn control_location_trip(
        &self,
        device_id: &str,
        action: api::LocationTripControlAction,
        mode: Option<api::LocationTravelMode>,
    ) -> TrailClientResult<LocationTripStatus> {
        self.log.push(Invocation::Control(device_id.into(), action, mode));
        Ok(trip(device_id))
    }
}

#[tokio::test]
async fn dispatches_set_and_clear_exactly_once_without_preflight_or_semantic_bounds() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), Some(ENVIRONMENT_DEVICE)).await;

    // Out-of-range values are structurally valid numbers. The real client owns bounds.
    let arguments = json!({ "operation": "set", "deviceId": DEVICE, "latitude": 91, "longitude": 181 });
    let setting = session.routed(&TOOLS, arguments).await;
    let clearing = session.routed(&TOOLS, json!({ "operation": "clear" })).await;

    assert_eq!(setting.output(), &serde_json::to_value(set_result()).unwrap());
    assert_eq!(clearing.output(), &serde_json::to_value(clear_result()).unwrap());
    let content = setting.output();
    assert_eq!(content["deviceID"], DEVICE);
    assert_eq!(content["sessionID"], "session-location");
    assert!(content.get("deviceId").is_none());
    assert!(content.get("sessionId").is_none());
    assert!(content.get("coordinates").is_some());
    assert!(clearing.output().get("coordinates").is_none());
    assert_eq!(
        client.log.entries(),
        [Invocation::Set(DEVICE.into(), 91.0, 181.0, None), Invocation::Clear(ENVIRONMENT_DEVICE.into())]
    );
}

#[test]
fn advertises_closed_variants_and_the_exact_public_output() {
    let published = TOOLS.map(tool);
    assert!(published.iter().all(|one| one.input_schema["$schema"] == DIALECT));
    let inputs: Vec<Value> = published.iter().flat_map(|one| branches(&one.input_schema)).collect();
    assert_eq!(inputs.len(), 13);
    assert!(inputs.iter().all(|input| input["additionalProperties"] == false));
    // The two tools with one operation do not publish it.
    let words: BTreeSet<String> = inputs
        .iter()
        .filter_map(|input| input["properties"]["operation"]["const"].as_str().map(str::to_owned))
        .collect();
    assert_eq!(
        words,
        set([
            "current", "search", "set", "clear", "places", "start", "trip", "pause", "resume", "stop",
            "configure",
        ])
    );
    let branch = |word: &str| {
        inputs.iter().find(|input| input["properties"]["operation"]["const"] == word).unwrap().clone()
    };
    let setting = branch("set");
    assert_eq!(
        property_names(&setting),
        set(["operation", "deviceId", "latitude", "longitude", "name", "detail", "placeId"])
    );
    assert_eq!(setting["required"], json!(["operation", "latitude", "longitude"]));
    let clear = branch("clear");
    assert_eq!(property_names(&clear), set(["operation", "deviceId"]));
    assert_eq!(clear["required"], json!(["operation"]));
    // The places are shared by every device: their operations take no device.
    assert_eq!(property_names(&branch("places")), set(["operation"]));

    let outputs: Vec<Value> = published.iter().map(|one| one.output_schema.clone().unwrap()).collect();
    assert!(outputs.iter().all(|output| output["$schema"] == DIALECT));
    let results: Vec<Value> = outputs.iter().flat_map(branches).collect();
    assert!(results.iter().all(|result| result["additionalProperties"] == false));
    let shapes: BTreeSet<BTreeSet<String>> = results
        .iter()
        .map(|result| {
            let mut names = property_names(result);
            names.remove("userDecision");
            names
        })
        .collect();
    assert_eq!(shapes.len(), 5);
    // The mutation result is intentionally `deviceID`/`sessionID`, unlike other results.
    let mutation = published[1].output_schema.clone().unwrap();
    let mut names = property_names(&mutation);
    names.remove("userDecision");
    assert_eq!(names, set(["deviceID", "sessionID", "generation", "mutation", "coordinates", "metadata"]));
    let required: BTreeSet<String> =
        mutation["required"].as_array().unwrap().iter().map(|one| one.as_str().unwrap().to_owned()).collect();
    assert_eq!(required, set(["deviceID", "sessionID", "generation", "mutation", "metadata"]));
}

#[tokio::test]
async fn rejects_invalid_discriminants_and_branch_shapes_without_calling_the_client() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), Some(DEVICE)).await;
    for arguments in [
        json!({}),
        json!({ "operation": "travel" }),
        json!({ "operation": "set", "latitude": 1 }),
        json!({ "operation": "set", "latitude": "north", "longitude": 2 }),
        json!({ "operation": "clear", "latitude": 1 }),
        json!({ "operation": "clear", "token": "secret" }),
        json!({ "operation": "places", "deviceId": "ios:one" }),
        json!({ "operation": "save_route", "name": "Loop" }),
        json!({ "operation": "start" }),
        json!({ "operation": "start", "mode": "car" }),
        json!({ "operation": "start", "mode": "car", "query": "park", "placeId": "I1" }),
        json!({ "operation": "start", "routeId": "x", "mode": "car", "query": "park" }),
        json!({ "operation": "start", "mode": "car", "query": "park", "speedMultiplier": 5 }),
        json!({ "operation": "pause", "loops": true }),
        json!({ "operation": "pause", "mode": "car" }),
        json!({ "operation": "configure" }),
        json!({ "operation": "search" }),
        json!({ "operation": "set", "latitude": 1, "longitude": 2, "detail": "Street" }),
        json!({ "operation": "rewind" }),
    ] {
        let result = session.routed(&TOOLS, arguments.clone()).await;
        assert!(result.is_error(), "{arguments}");
    }
    // The place tools publish no operation and reject a missing or malformed id.
    for arguments in [
        json!({}),
        json!({ "id": "not-a-uuid" }),
        json!({ "operation": "delete_place", "id": PLACE }),
    ] {
        let result = session.call("delete_location_place", arguments.clone()).await;
        assert!(result.is_error(), "{arguments}");
    }
    assert_eq!(client.log.entries(), []);
}

#[tokio::test]
async fn places_readback_and_trip_operations_dispatch_once_with_the_exact_arguments() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), Some(ENVIRONMENT_DEVICE)).await;
    let place = Uuid::try_parse(PLACE).unwrap();

    let calls = [
        ("get_location", json!({ "operation": "current", "deviceId": DEVICE })),
        ("get_location", json!({ "operation": "places" })),
        ("save_location_place", json!({ "name": "Home", "latitude": -23.5, "longitude": -46.6 })),
        ("delete_location_place", json!({ "id": PLACE })),
        ("get_location", json!({ "operation": "search", "query": "park", "limit": 3 })),
        ("save_location_place", json!({ "id": PLACE, "pinned": true })),
        ("control_location_trip", json!({ "operation": "start", "query": "Ibirapuera", "mode": "car" })),
        ("get_location", json!({ "operation": "trip" })),
        ("control_location_trip", json!({ "operation": "configure", "mode": "walk" })),
    ];
    for (name, arguments) in calls {
        session.call(name, arguments).await.output();
    }

    assert_eq!(
        client.log.entries(),
        [
            Invocation::Current(DEVICE.into()),
            Invocation::Places,
            Invocation::Save(None, "Home".into(), None, at(-23.5, -46.6), None, None),
            Invocation::Delete(place),
            Invocation::Search("park".into(), None, Some(3)),
            Invocation::Pin(place, true),
            Invocation::Start(
                ENVIRONMENT_DEVICE.into(),
                LocationTripDestination::Query("Ibirapuera".into()),
                api::LocationTravelMode::Car,
            ),
            Invocation::Trip(ENVIRONMENT_DEVICE.into()),
            Invocation::Control(
                ENVIRONMENT_DEVICE.into(),
                api::LocationTripControlAction::Configure,
                Some(api::LocationTravelMode::Walk),
            ),
        ]
    );
}

#[tokio::test]
async fn every_output_conforms_to_the_closed_output_schema_with_iso_8601_place_dates() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client, Some(ENVIRONMENT_DEVICE)).await;
    for arguments in [
        json!({ "operation": "current" }),
        json!({ "operation": "places" }),
        json!({ "operation": "trip" }),
        json!({ "operation": "search", "query": "park" }),
    ] {
        let input = tool(route(&TOOLS, &arguments)).input_schema;
        assert_eq!(violations(&arguments, &input), Vec::<String>::new());
        // The session holds each answer to the output schema.
        session.routed(&TOOLS, arguments).await.output();
    }
    let places = session.routed(&TOOLS, json!({ "operation": "places" })).await;
    assert_eq!(places.output()["places"][0]["createdAt"], "2026-10-28T12:00:00Z");
    assert!(places.output().get("routes").is_none());
}
