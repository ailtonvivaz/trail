//! The location topics.

use std::time::Duration;

use serde_json::json;

use crate::observation_topics::support::Daemon;

#[tokio::test(start_paused = true)]
async fn a_device_that_never_took_a_trip_reads_idle_with_an_empty_road() {
    let daemon = Daemon::new();
    let mut trip = daemon.subscribe(daemon.of_device("locationTrip")).await.unwrap();
    assert_eq!(trip.next().await["phase"], "idle");
    let mut road = daemon.subscribe(daemon.of_device("locationTripPath")).await.unwrap();
    let road_value = road.next().await;
    assert_eq!(road_value["pathRevision"], 0);
    assert_eq!(road_value["points"], json!([]));
    trip.assert_quiet(Duration::from_secs(120)).await;
}

#[tokio::test(start_paused = true)]
async fn the_saved_places_are_read_on_subscribe_and_refuse_parameters() {
    let daemon = Daemon::new();
    let mut places = daemon.subscribe(daemon.global("locationPlaces")).await.unwrap();
    assert_eq!(places.next().await["places"], json!([]));
    let (_, _, field) = daemon.refusal(daemon.of_device_with("locationTrip", &[("speed", "1")])).await;
    assert_eq!(field.as_deref(), Some("params.speed"));
}
