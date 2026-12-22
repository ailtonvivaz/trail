use crate::location_models::LocationCoordinates;
use crate::location_place::LocationPlace;
use crate::location_places_models::{LocationGeometry, LocationPlacesError, LocationTravelMode};
use crate::location_trip_path::LocationTripPath;
use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;
use tokio::task::JoinHandle;
use tokio_util::sync::CancellationToken;
use trail_base::{OnDrop, SharedClock, TrailError, TrailErrorCode, TrailResult};

/// Where a trip's steps go.
#[async_trait]
pub trait LocationTripPositionSink: Send + Sync {
    /// `place` is `Some` only on the final step of a trip (the destination), so arrival titles the
    /// applied state; every other step passes `None`.
    async fn set_location(
        &self,
        coordinates: LocationCoordinates,
        place: Option<LocationPlace>,
    ) -> TrailResult<()>;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum LocationTripPhase {
    Idle,
    /// The daemon is tracing the road (planner running); no position is stepping yet.
    Routing,
    Playing,
    Paused,
    Stopped,
    Completed,
    Failed,
}

impl LocationTripPhase {
    pub const ALL: [Self; 7] =
        [Self::Idle, Self::Routing, Self::Playing, Self::Paused, Self::Stopped, Self::Completed, Self::Failed];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Idle => "idle",
            Self::Routing => "routing",
            Self::Playing => "playing",
            Self::Paused => "paused",
            Self::Stopped => "stopped",
            Self::Completed => "completed",
            Self::Failed => "failed",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum LocationTripFailureReason {
    NoRoute,
    PlaceNotFound,
    OriginUnknown,
    GeoUnavailable,
    Device,
}

impl LocationTripFailureReason {
    pub const ALL: [Self; 5] =
        [Self::NoRoute, Self::PlaceNotFound, Self::OriginUnknown, Self::GeoUnavailable, Self::Device];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::NoRoute => "noRoute",
            Self::PlaceNotFound => "placeNotFound",
            Self::OriginUnknown => "originUnknown",
            Self::GeoUnavailable => "geoUnavailable",
            Self::Device => "device",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LocationTripStatus {
    pub phase: LocationTripPhase,
    #[serde(rename = "ownerID", default, skip_serializing_if = "Option::is_none")]
    pub owner_id: Option<String>,
    #[serde(rename = "currentSegmentIndex", default, skip_serializing_if = "Option::is_none")]
    pub current_segment_index: Option<usize>,
    #[serde(rename = "currentCoordinates", default, skip_serializing_if = "Option::is_none")]
    pub current_coordinates: Option<LocationCoordinates>,
    #[serde(rename = "elapsedMilliseconds")]
    pub elapsed_milliseconds: u64,
    #[serde(rename = "distanceMeters")]
    pub distance_meters: f64,
    #[serde(rename = "pathDistanceMeters")]
    pub path_distance_meters: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<LocationTravelMode>,
    #[serde(rename = "effectiveSpeedMetersPerSecond", default, skip_serializing_if = "Option::is_none")]
    pub effective_speed_meters_per_second: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub destination: Option<LocationPlace>,
    #[serde(rename = "pathRevision", default, skip_serializing_if = "Option::is_none")]
    pub path_revision: Option<u64>,
    #[serde(rename = "remainingMeters")]
    pub remaining_meters: f64,
    #[serde(rename = "remainingSeconds", default, skip_serializing_if = "Option::is_none")]
    pub remaining_seconds: Option<f64>,
    #[serde(rename = "failureReason", default, skip_serializing_if = "Option::is_none")]
    pub failure_reason: Option<LocationTripFailureReason>,
    #[serde(rename = "failureDescription", default, skip_serializing_if = "Option::is_none")]
    pub failure_description: Option<String>,
}

impl LocationTripStatus {
    pub fn fraction_completed(&self) -> f64 {
        if self.path_distance_meters <= 0.0 {
            return if self.phase == LocationTripPhase::Completed { 1.0 } else { 0.0 };
        }
        (self.distance_meters / self.path_distance_meters).clamp(0.0, 1.0)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum LocationTripPlayerError {
    InvalidState { expected: &'static str, actual: LocationTripPhase },
}

impl fmt::Display for LocationTripPlayerError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let Self::InvalidState { expected, actual } = self;
        write!(f, "The location trip must be {expected}, but is {}.", actual.as_str())
    }
}

impl std::error::Error for LocationTripPlayerError {}

/// Why a trip did not start.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LocationTripStartError {
    InvalidTrip(LocationPlacesError),
    /// The first step failed on the device.
    Device(TrailError),
    /// Another action stopped or replaced the trip while its first step was in flight.
    Superseded,
}

impl fmt::Display for LocationTripStartError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidTrip(error) => error.fmt(f),
            Self::Device(error) => error.fmt(f),
            Self::Superseded => f.write_str("The location trip was stopped or replaced while it started."),
        }
    }
}

impl std::error::Error for LocationTripStartError {}

type StatusListener = Box<dyn Fn(LocationTripStatus) + Send + Sync>;

struct State {
    phase: LocationTripPhase,
    path: Option<Arc<LocationTripPath>>,
    mode: Option<LocationTravelMode>,
    destination: Option<LocationPlace>,
    path_revision: Option<u64>,
    owner_id: Option<String>,
    run_id: Option<u64>,
    last_run_id: u64,
    worker: Option<(CancellationToken, JoinHandle<()>)>,
    current_segment_index: Option<usize>,
    current_coordinates: Option<LocationCoordinates>,
    elapsed_milliseconds: u64,
    distance_meters: f64,
    failure_reason: Option<LocationTripFailureReason>,
    failure_description: Option<String>,
}

struct Inner {
    sink: Arc<dyn LocationTripPositionSink>,
    clock: SharedClock,
    on_status_change: Option<StatusListener>,
    state: Mutex<State>,
}

/// One trip per device. Any client may pause, resume, stop, reconfigure or replace it (the owner id
/// is kept for attribution, not for permission): the last action wins.
#[derive(Clone)]
pub struct LocationTripPlayer(Arc<Inner>);

impl LocationTripPlayer {
    pub fn new(sink: Arc<dyn LocationTripPositionSink>, clock: SharedClock) -> Self {
        Self::build(sink, clock, None)
    }

    /// `listener` is told every status this player takes, in order, as it takes it (routing,
    /// start, each step, pause, resume, configure, stop, the end): its owner publishes them
    /// instead of reading on a timer. It runs while the player is locked and must not call back.
    pub fn with_listener(
        sink: Arc<dyn LocationTripPositionSink>,
        clock: SharedClock,
        listener: impl Fn(LocationTripStatus) + Send + Sync + 'static,
    ) -> Self {
        Self::build(sink, clock, Some(Box::new(listener)))
    }

    fn build(
        sink: Arc<dyn LocationTripPositionSink>,
        clock: SharedClock,
        on_status_change: Option<StatusListener>,
    ) -> Self {
        Self(Arc::new(Inner {
            sink,
            clock,
            on_status_change,
            state: Mutex::new(State {
                phase: LocationTripPhase::Idle,
                path: None,
                mode: None,
                destination: None,
                path_revision: None,
                owner_id: None,
                run_id: None,
                last_run_id: 0,
                worker: None,
                current_segment_index: None,
                current_coordinates: None,
                elapsed_milliseconds: 0,
                distance_meters: 0.0,
                failure_reason: None,
                failure_description: None,
            }),
        }))
    }

    pub fn status(&self) -> LocationTripStatus {
        make_status(&self.0.lock())
    }

    /// Publishes the `routing` phase while the daemon's planner traces the road. A running trip is
    /// superseded (its worker is cancelled); the device stays where the last step left it.
    pub async fn mark_routing(
        &self,
        destination: Option<LocationPlace>,
        mode: Option<LocationTravelMode>,
        owner_id: Option<&str>,
    ) {
        self.end_run().await;
        let mut state = self.0.lock();
        reset_progress(&mut state);
        state.path = None;
        state.path_revision = None;
        state.mode = mode;
        state.destination = destination;
        state.owner_id = owner_id.and_then(normalized_owner);
        state.phase = LocationTripPhase::Routing;
        self.0.notify(&state);
    }

    /// Publishes `failed` with a reason when the planner (or the origin) could not produce a path.
    pub async fn mark_failed(&self, reason: LocationTripFailureReason, description: Option<String>) {
        self.end_run().await;
        let mut state = self.0.lock();
        state.phase = LocationTripPhase::Failed;
        state.owner_id = None;
        state.failure_reason = Some(reason);
        state.failure_description = description;
        self.0.notify(&state);
    }

    /// Starts `path` at its first point. A trip already running is superseded.
    pub async fn start(
        &self,
        path: LocationTripPath,
        owner_id: &str,
        path_revision: Option<u64>,
    ) -> Result<(), LocationTripStartError> {
        let Some(owner) = normalized_owner(owner_id) else {
            return Err(LocationTripStartError::InvalidTrip(LocationPlacesError::InvalidValue {
                field: "ownerID",
                reason: "must not be empty".into(),
            }));
        };
        self.end_run().await;
        let path = Arc::new(path);
        let run_id = {
            let mut state = self.0.lock();
            reset_progress(&mut state);
            state.last_run_id += 1;
            let run_id = state.last_run_id;
            state.mode = Some(path.mode);
            state.destination = path.destination.clone();
            state.path_revision = path_revision;
            state.owner_id = Some(owner);
            state.run_id = Some(run_id);
            state.phase = LocationTripPhase::Playing;
            state.current_segment_index = Some(0);
            state.current_coordinates = Some(path.points[0]);
            state.path = Some(path.clone());
            self.0.notify(&state);
            run_id
        };

        let arrives_at_once = path.distance_meters == 0.0;
        let inner = self.0.clone();
        let abandoned = OnDrop::new(move || inner.cancel_start(run_id));
        let place = if arrives_at_once { path.destination.clone() } else { None };
        let first_step = self.0.sink.set_location(path.points[0], place).await;
        abandoned.disarm();
        if let Err(error) = first_step {
            if error.code == TrailErrorCode::Cancelled {
                self.0.cancel_start(run_id);
            } else {
                self.0.fail(run_id, &error);
            }
            return Err(LocationTripStartError::Device(error));
        }
        let mut state = self.0.lock();
        if state.run_id != Some(run_id) {
            return Err(LocationTripStartError::Superseded);
        }
        match state.phase {
            // A pause that landed while the first step was in flight is valid: resume launches the worker.
            LocationTripPhase::Paused => {}
            LocationTripPhase::Playing if arrives_at_once => self.0.complete(&mut state),
            LocationTripPhase::Playing => launch_worker(&self.0, &mut state, run_id),
            _ => return Err(LocationTripStartError::Superseded),
        }
        Ok(())
    }

    pub async fn pause(&self) -> Result<(), LocationTripPlayerError> {
        let worker = {
            let mut state = self.0.lock();
            if state.phase != LocationTripPhase::Playing {
                return Err(invalid_state("playing", state.phase));
            }
            state.phase = LocationTripPhase::Paused;
            let worker = cancel_worker(&mut state);
            self.0.notify(&state);
            worker
        };
        join(worker).await;
        Ok(())
    }

    pub fn resume(&self) -> Result<(), LocationTripPlayerError> {
        let mut state = self.0.lock();
        if state.phase != LocationTripPhase::Paused {
            return Err(invalid_state("paused", state.phase));
        }
        let Some(run_id) = state.run_id else {
            return Err(invalid_state("an active trip", state.phase));
        };
        state.phase = LocationTripPhase::Playing;
        launch_worker(&self.0, &mut state, run_id);
        self.0.notify(&state);
        Ok(())
    }

    /// Changes the travel mode of the running trip: only the speed, from the next step; the road is
    /// not re-traced.
    pub fn configure(&self, mode: LocationTravelMode) -> Result<LocationTripStatus, LocationTripPlayerError> {
        let mut state = self.0.lock();
        if !matches!(state.phase, LocationTripPhase::Playing | LocationTripPhase::Paused) {
            return Err(invalid_state("playing or paused", state.phase));
        }
        state.mode = Some(mode);
        self.0.notify(&state);
        Ok(make_status(&state))
    }

    /// Ends the trip where it is (also while the road is still being traced).
    pub async fn stop(&self) -> Result<(), LocationTripPlayerError> {
        let worker = {
            let mut state = self.0.lock();
            if !matches!(
                state.phase,
                LocationTripPhase::Playing | LocationTripPhase::Paused | LocationTripPhase::Routing
            ) {
                return Err(invalid_state("routing, playing or paused", state.phase));
            }
            state.phase = LocationTripPhase::Stopped;
            state.owner_id = None;
            state.run_id = None;
            let worker = cancel_worker(&mut state);
            self.0.notify(&state);
            worker
        };
        join(worker).await;
        Ok(())
    }

    /// Cancels the worker of a running trip without publishing a status; the caller publishes the
    /// next one.
    async fn end_run(&self) {
        let worker = {
            let mut state = self.0.lock();
            state.run_id = None;
            cancel_worker(&mut state)
        };
        join(worker).await;
    }
}

fn invalid_state(expected: &'static str, actual: LocationTripPhase) -> LocationTripPlayerError {
    LocationTripPlayerError::InvalidState { expected, actual }
}

fn normalized_owner(value: &str) -> Option<String> {
    let normalized = value.trim();
    (!normalized.is_empty()).then(|| normalized.to_owned())
}

fn reset_progress(state: &mut State) {
    state.current_segment_index = None;
    state.current_coordinates = None;
    state.elapsed_milliseconds = 0;
    state.distance_meters = 0.0;
    state.failure_reason = None;
    state.failure_description = None;
}

/// The worker is told to stop, not aborted: a step already on its way to the device finishes, and
/// whoever cancelled waits for it.
fn cancel_worker(state: &mut State) -> Option<JoinHandle<()>> {
    state.worker.take().map(|(cancel, task)| {
        cancel.cancel();
        task
    })
}

async fn join(worker: Option<JoinHandle<()>>) {
    if let Some(task) = worker
        && let Err(error) = task.await
        && error.is_panic()
    {
        std::panic::resume_unwind(error.into_panic());
    }
}

fn launch_worker(inner: &Arc<Inner>, state: &mut State, run_id: u64) {
    let cancel = CancellationToken::new();
    let task = tokio::spawn(drive(inner.clone(), run_id, cancel.clone()));
    state.worker = Some((cancel, task));
}

async fn drive(inner: Arc<Inner>, run_id: u64, cancel: CancellationToken) {
    let is_current =
        |state: &State| state.run_id == Some(run_id) && state.phase == LocationTripPhase::Playing;
    loop {
        {
            let state = inner.lock();
            if cancel.is_cancelled() || !is_current(&state) || state.path.is_none() {
                return;
            }
        }
        tokio::select! {
            biased;
            () = cancel.cancelled() => return,
            () = inner.clock.sleep_for(Duration::from_secs(1)) => {}
        }
        // Read after the sleep: a mode change during the second applies to this step.
        let (path, travelled, reaches_end) = {
            let state = inner.lock();
            if cancel.is_cancelled() || !is_current(&state) {
                return;
            }
            let (Some(path), Some(mode)) = (state.path.clone(), state.mode) else { return };
            let candidate = state.distance_meters + mode.default_speed_meters_per_second();
            let reaches_end = candidate >= path.distance_meters;
            let travelled = candidate.min(path.distance_meters);
            (path, travelled, reaches_end)
        };
        let (coordinates, segment_index) = match LocationGeometry::position(&path.points, travelled) {
            Ok(position) => position,
            Err(error) => {
                inner.fail(run_id, &error);
                return;
            }
        };
        let place = if reaches_end { path.destination.clone() } else { None };
        match inner.sink.set_location(coordinates, place).await {
            Ok(()) => {}
            Err(error) if error.code == TrailErrorCode::Cancelled => return,
            Err(error) => {
                inner.fail(run_id, &error);
                return;
            }
        }
        let mut state = inner.lock();
        if cancel.is_cancelled() || !is_current(&state) {
            return;
        }
        state.elapsed_milliseconds += 1_000;
        state.distance_meters = travelled;
        state.current_segment_index = Some(segment_index);
        state.current_coordinates = Some(coordinates);
        if reaches_end {
            inner.complete(&mut state);
            return;
        }
        inner.notify(&state);
    }
}

impl Inner {
    fn lock(&self) -> MutexGuard<'_, State> {
        // No panic can happen halfway through a transition.
        self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    fn complete(&self, state: &mut State) {
        state.phase = LocationTripPhase::Completed;
        state.owner_id = None;
        state.run_id = None;
        state.worker = None;
        self.notify(state);
    }

    fn cancel_start(&self, run_id: u64) {
        let mut state = self.lock();
        if state.run_id != Some(run_id) {
            return;
        }
        state.phase = LocationTripPhase::Stopped;
        state.owner_id = None;
        state.run_id = None;
        state.worker = None;
        state.failure_reason = None;
        state.failure_description = None;
        self.notify(&state);
    }

    fn fail(&self, run_id: u64, error: &dyn fmt::Display) {
        let mut state = self.lock();
        if state.run_id != Some(run_id) {
            return;
        }
        state.phase = LocationTripPhase::Failed;
        state.owner_id = None;
        state.run_id = None;
        state.worker = None;
        state.failure_reason = Some(LocationTripFailureReason::Device);
        state.failure_description = Some(error.to_string());
        self.notify(&state);
    }

    fn notify(&self, state: &State) {
        if let Some(listener) = &self.on_status_change {
            listener(make_status(state));
        }
    }
}

fn make_status(state: &State) -> LocationTripStatus {
    use LocationTripPhase::{Completed, Failed, Idle, Paused, Playing, Routing, Stopped};
    let path_distance = state.path.as_ref().map_or(0.0, |path| path.distance_meters);
    let speed = state.mode.map(LocationTravelMode::default_speed_meters_per_second);
    let remaining = match state.phase {
        Completed | Idle | Routing => 0.0,
        Playing | Paused | Stopped | Failed => {
            state.path.as_ref().map_or(0.0, |path| path.remaining(state.distance_meters))
        }
    };
    let remaining_seconds = match state.phase {
        Playing | Paused => speed.map(|speed| remaining / speed),
        Completed => Some(0.0),
        Idle | Routing | Stopped | Failed => None,
    };
    LocationTripStatus {
        phase: state.phase,
        owner_id: state.owner_id.clone(),
        current_segment_index: state.current_segment_index,
        current_coordinates: state.current_coordinates,
        elapsed_milliseconds: state.elapsed_milliseconds,
        distance_meters: state.distance_meters,
        path_distance_meters: path_distance,
        mode: state.mode,
        effective_speed_meters_per_second: speed,
        destination: state.destination.clone(),
        path_revision: state.path_revision,
        remaining_meters: remaining,
        remaining_seconds,
        failure_reason: state.failure_reason,
        failure_description: state.failure_description.clone(),
    }
}
