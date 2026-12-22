//! A trip stepping a device along its path, one second of fake time at a time.

use async_trait::async_trait;
use std::sync::{Arc, Mutex};
use tokio::sync::Notify;
use trail_base::TrailResult;
use trail_base::testing::FakeRuntimeClock;
use trail_location::*;

const SECOND: u64 = 1_000_000_000;

#[derive(Default)]
struct SinkSpy {
    steps: Mutex<Vec<(LocationCoordinates, Option<LocationPlace>)>>,
}

impl SinkSpy {
    fn coordinates(&self) -> Vec<LocationCoordinates> {
        self.steps.lock().unwrap().iter().map(|step| step.0).collect()
    }
}

#[async_trait]
impl LocationTripPositionSink for SinkSpy {
    async fn set_location(&self, coordinates: LocationCoordinates, place: Option<LocationPlace>) -> TrailResult<()> {
        self.steps.lock().unwrap().push((coordinates, place));
        Ok(())
    }
}

/// Holds the first step until released, so a test can act while it is in flight.
#[derive(Default)]
struct GatedFirstStepSink {
    calls: Mutex<usize>,
    started: Notify,
    release: Notify,
}

#[async_trait]
impl LocationTripPositionSink for GatedFirstStepSink {
    async fn set_location(&self, _: LocationCoordinates, _: Option<LocationPlace>) -> TrailResult<()> {
        let first = {
            let mut calls = self.calls.lock().unwrap();
            *calls += 1;
            *calls == 1
        };
        if first {
            self.started.notify_one();
            self.release.notified().await;
        }
        Ok(())
    }
}

#[derive(Default)]
struct Recorder(Mutex<Vec<LocationTripStatus>>);

impl Recorder {
    fn statuses(&self) -> Vec<LocationTripStatus> {
        self.0.lock().unwrap().clone()
    }

    fn phases(&self) -> Vec<LocationTripPhase> {
        self.statuses().iter().map(|status| status.phase).collect()
    }
}

struct Trip {
    sink: Arc<SinkSpy>,
    clock: Arc<FakeRuntimeClock>,
    recorder: Arc<Recorder>,
    player: LocationTripPlayer,
}

fn trip() -> Trip {
    let sink = Arc::new(SinkSpy::default());
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let recorder = Arc::new(Recorder::default());
    let heard = recorder.clone();
    let player = LocationTripPlayer::with_listener(sink.clone(), clock.clone(), move |status| {
        heard.0.lock().unwrap().push(status);
    });
    Trip { sink, clock, recorder, player }
}

async fn until(condition: impl Fn() -> bool) {
    for _ in 0..1_000 {
        if condition() {
            return;
        }
        tokio::task::yield_now().await;
    }
    panic!("condition did not become true");
}

fn at(longitude: f64) -> LocationCoordinates {
    LocationCoordinates::new(0.0, longitude).unwrap()
}

/// About 15.6 m: a car (16.7 m/s) arrives in one step.
fn short_path() -> LocationTripPath {
    let destination = LocationPlace::new("Office", None, at(0.00014), None).unwrap();
    LocationTripPath::new(vec![at(0.0), at(0.00014)], LocationTravelMode::Car, Some(destination)).unwrap()
}

/// About 111 m: a car needs seven steps, a walk far more.
fn long_path(mode: LocationTravelMode) -> LocationTripPath {
    LocationTripPath::new(vec![at(0.0), at(0.001)], mode, None).unwrap()
}

#[tokio::test]
async fn follows_the_path_titles_the_arrival_and_releases_its_owner() {
    let trip = trip();
    let path = short_path();
    trip.player.start(path.clone(), "desktop", None).await.unwrap();
    trip.clock.wait_for_sleep_until(SECOND).await;
    assert_eq!(trip.sink.coordinates().len(), 1);

    trip.clock.advance_to(SECOND);
    until(|| trip.player.status().phase == LocationTripPhase::Completed).await;

    let status = trip.player.status();
    assert_eq!(status.owner_id, None);
    assert_eq!(status.current_segment_index, Some(0));
    assert_eq!(status.current_coordinates, path.points.last().copied());
    assert_eq!(status.mode, Some(LocationTravelMode::Car));
    assert_eq!(status.effective_speed_meters_per_second, Some(16.7));
    assert_eq!(status.elapsed_milliseconds, 1_000);
    assert!((status.distance_meters - status.path_distance_meters).abs() < 0.01);
    assert_eq!(status.remaining_meters, 0.0);
    assert_eq!(status.destination, path.destination);
    assert_eq!(trip.sink.coordinates(), path.points);
    // Only the arrival carries the destination.
    let places: Vec<_> = trip.sink.steps.lock().unwrap().iter().map(|step| step.1.clone()).collect();
    assert_eq!(places, [None, path.destination]);
    assert_eq!(trip.recorder.phases(), [LocationTripPhase::Playing, LocationTripPhase::Completed]);
}

#[tokio::test]
async fn pause_cancels_the_pending_step_and_resume_continues() {
    let trip = trip();
    trip.player.start(long_path(LocationTravelMode::Car), "desktop", None).await.unwrap();
    trip.clock.wait_for_pending_sleeps(1).await;

    trip.player.pause().await.unwrap();
    assert_eq!(trip.player.status().phase, LocationTripPhase::Paused);
    assert_eq!(trip.clock.pending_sleeps(), 0);
    assert_eq!(trip.sink.coordinates().len(), 1);

    trip.player.resume().unwrap();
    trip.clock.wait_for_pending_sleeps(1).await;
    trip.clock.advance_by(SECOND);
    until(|| trip.sink.coordinates().len() == 2).await;
    assert_eq!(trip.player.status().phase, LocationTripPhase::Playing);
    trip.player.stop().await.unwrap();
}

#[tokio::test]
async fn a_pause_during_the_first_step_is_not_a_cancellation() {
    let sink = Arc::new(GatedFirstStepSink::default());
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let player = LocationTripPlayer::new(sink.clone(), clock.clone());

    let starter = player.clone();
    let starting =
        tokio::spawn(async move { starter.start(long_path(LocationTravelMode::Car), "desktop", None).await });
    sink.started.notified().await;
    player.pause().await.unwrap();
    sink.release.notify_one();
    starting.await.unwrap().unwrap();

    assert_eq!(player.status().phase, LocationTripPhase::Paused);
    assert_eq!(clock.pending_sleeps(), 0);

    player.resume().unwrap();
    clock.wait_for_pending_sleeps(1).await;
    assert_eq!(player.status().phase, LocationTripPhase::Playing);
    player.stop().await.unwrap();
}

#[tokio::test]
async fn an_abandoned_start_stops_the_trip() {
    let sink = Arc::new(GatedFirstStepSink::default());
    let player = LocationTripPlayer::new(sink.clone(), Arc::new(FakeRuntimeClock::new(0)));
    let starter = player.clone();
    let starting =
        tokio::spawn(async move { starter.start(long_path(LocationTravelMode::Car), "desktop", None).await });
    sink.started.notified().await;
    starting.abort();
    assert!(starting.await.unwrap_err().is_cancelled());

    assert_eq!(player.status().phase, LocationTripPhase::Stopped);
    assert_eq!(player.status().owner_id, None);
}

#[tokio::test]
async fn any_client_may_stop_and_no_later_coordinates_arrive() {
    let trip = trip();
    trip.player.start(long_path(LocationTravelMode::Car), "owner-a", None).await.unwrap();
    trip.clock.wait_for_pending_sleeps(1).await;

    trip.player.stop().await.unwrap();
    trip.clock.advance_by(SECOND);
    tokio::task::yield_now().await;

    let status = trip.player.status();
    assert_eq!(status.phase, LocationTripPhase::Stopped);
    assert_eq!(status.owner_id, None);
    assert_eq!(trip.sink.coordinates().len(), 1);
}

#[tokio::test]
async fn configure_changes_only_the_speed_and_needs_a_running_trip() {
    let trip = trip();
    assert!(trip.player.configure(LocationTravelMode::Bike).is_err());
    trip.player.start(long_path(LocationTravelMode::Walk), "desktop", None).await.unwrap();
    trip.clock.wait_for_pending_sleeps(1).await;
    trip.player.pause().await.unwrap();

    let configured = trip.player.configure(LocationTravelMode::Car).unwrap();
    assert_eq!(configured.mode, Some(LocationTravelMode::Car));
    assert_eq!(configured.effective_speed_meters_per_second, Some(16.7));

    trip.player.resume().unwrap();
    trip.clock.wait_for_pending_sleeps(1).await;
    trip.clock.advance_by(SECOND);
    until(|| trip.sink.coordinates().len() == 2).await;
    until(|| trip.player.status().distance_meters == 16.7).await;
    trip.player.stop().await.unwrap();
}

#[tokio::test]
async fn tells_every_status_it_takes_in_order() {
    use LocationTripPhase::{Paused, Playing, Stopped};
    let trip = trip();
    trip.player.start(long_path(LocationTravelMode::Car), "desktop", None).await.unwrap();
    trip.clock.wait_for_pending_sleeps(1).await;
    trip.clock.advance_by(SECOND);
    until(|| trip.recorder.statuses().len() == 2).await;

    trip.player.pause().await.unwrap();
    trip.player.resume().unwrap();
    trip.player.configure(LocationTravelMode::Bike).unwrap();
    trip.player.stop().await.unwrap();

    let statuses = trip.recorder.statuses();
    assert_eq!(trip.recorder.phases(), [Playing, Playing, Paused, Playing, Playing, Stopped]);
    assert_eq!(statuses[0].elapsed_milliseconds, 0);
    assert_eq!(statuses[1].elapsed_milliseconds, 1_000);
    assert_eq!(statuses[4].mode, Some(LocationTravelMode::Bike));
    assert_eq!(statuses.last(), Some(&trip.player.status()));
}

#[tokio::test]
async fn publishes_routing_and_failure_without_a_path() {
    let trip = trip();
    let destination = LocationPlace::new("Park", None, LocationCoordinates::new(1.0, 1.0).unwrap(), None).unwrap();

    trip.player.mark_routing(Some(destination.clone()), Some(LocationTravelMode::Walk), Some("desktop")).await;
    trip.player.mark_failed(LocationTripFailureReason::NoRoute, Some("No road.".into())).await;

    let statuses = trip.recorder.statuses();
    assert_eq!(trip.recorder.phases(), [LocationTripPhase::Routing, LocationTripPhase::Failed]);
    assert_eq!(statuses[0].destination, Some(destination));
    assert_eq!(statuses[1].failure_reason, Some(LocationTripFailureReason::NoRoute));
    assert_eq!(statuses[1].owner_id, None);
}
