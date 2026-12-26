//! Location routes: what a client sends is checked, and the saved places round-trip.

use serde_json::{Value, json};
use trail_base::TrailErrorCode;

use crate::support::{DEVICE, Daemon, client};

fn saved_place() -> Value {
    json!({
        "id": "00000000-0000-4000-8000-000000000001",
        "name": "Example Square",
        "coordinates": { "latitude": -23.55, "longitude": -46.63 },
        "pinned": false,
        "lastUsedAt": "2026-01-02T03:04:05Z",
        "createdAt": "2026-01-02T03:04:05Z",
        "updatedAt": "2026-01-02T03:04:05Z",
    })
}

#[tokio::test]
async fn a_saved_place_is_listed_pinned_and_deleted() {
    let daemon = Daemon::new();
    let saved = daemon.json("upsertLocationPlace", &saved_place()).await;
    assert_eq!(saved["places"][0]["name"], "Example Square");
    let id = saved["places"][0]["id"].as_str().unwrap().to_owned();

    let pinned = daemon.json("setLocationPlacePinned", &json!({ "id": id, "pinned": true })).await;
    assert_eq!(pinned["places"][0]["pinned"], true);
    assert_eq!(daemon.json("getLocationPlaces", &json!({})).await["places"], pinned["places"]);

    let deleted = daemon.json("deleteLocationPlace", &json!({ "id": id })).await;
    assert_eq!(deleted["places"], json!([]));
}

#[tokio::test]
async fn an_identifier_that_is_not_a_uuid_or_names_no_place_is_refused() {
    let daemon = Daemon::new();
    let refused = daemon.refusal("deleteLocationPlace", &json!({ "id": "home" })).await;
    assert_eq!(refused.message, "The identifier must be a UUID.");

    let missing = "00000000-0000-4000-8000-00000000000a";
    let refused = daemon.refusal("setLocationPlacePinned", &json!({ "id": missing, "pinned": true })).await;
    assert_eq!(refused.message, "No saved place has the ID 00000000-0000-4000-8000-00000000000A.");
}

#[tokio::test]
async fn a_trip_destination_is_exactly_one_choice() {
    let daemon = Daemon::new();
    for destination in [json!({}), json!({ "query": "airport", "placeId": "geo-1" })] {
        let body = client(json!({ "deviceId": DEVICE, "destination": destination, "mode": "car" }));
        let refused = daemon.refusal("startLocationTrip", &body).await;
        assert_eq!(refused.message, "A destination is exactly one of place, coordinates, placeId or query.");
    }
}

#[tokio::test]
async fn a_control_without_a_trip_or_without_its_mode_is_refused() {
    let daemon = Daemon::new();
    assert_eq!(daemon.json("getLocationTrip", &client(json!({ "deviceId": DEVICE }))).await["phase"], "idle");
    let configure = client(json!({ "deviceId": DEVICE, "action": "configure" }));
    let refused = daemon.refusal("controlLocationTrip", &configure).await;
    assert_eq!(refused.message, "A travel mode (walk, run, bike or car) is required.");
    let pause = client(json!({ "deviceId": DEVICE, "action": "pause" }));
    let refused = daemon.refusal("controlLocationTrip", &pause).await;
    assert_eq!(refused.code, TrailErrorCode::InvalidArgument);
    assert_eq!(refused.message, "Location trip is not active for the selected device.");
}
