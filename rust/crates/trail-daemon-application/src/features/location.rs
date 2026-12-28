//! Simulated location: the changes, the saved places and one road trip per device. Any client may
//! act on a device's location, and the last action wins.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use futures_util::future::join_all;
use time::OffsetDateTime;
use tokio::sync::watch;
use trail_base::{
    Buffering, ChangeSignal, ContinuousRuntimeClock, DeviceId, EventStream, OnDrop, OwnedTask, TrailError,
    TrailErrorCode, TrailResult, event_stream, merged_signals,
};
use trail_daemon_runtime::{DaemonDeviceStateBoard, DaemonRuntimeService};
use trail_daemon_services::{
    DaemonLocationTripControl, DaemonLocationTripController, DaemonLocationTripPathState, LocationTripRuntime,
    OpenedSession, PublishLocationTrip,
};
use trail_location::{
    LocationAppliedProvenance, LocationCoordinates, LocationGeoError, LocationGeoService, LocationMutationResult,
    LocationPlace, LocationPlacesError, LocationPlacesSnapshot, LocationPlacesStore, LocationReadbackResult,
    LocationRoadPath, LocationRoadTransport, LocationTravelMode, LocationTripDestination, LocationTripFailureReason,
    LocationTripPhase, LocationTripPlanError, LocationTripPlanner, LocationTripStartError, LocationTripStatus,
    SavedLocationPlace,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::SessionOwnerRequest;
use trail_session::DeviceSessionAccess;
use uuid::Uuid;

use crate::{DaemonFeature, DeviceTransition};

static LOG: Logger = Logger::new(Area::Daemon, "location");

/// The geo service of a host with no map resolver: every call answers
/// `LocationGeoError::Unavailable`, which the daemon reports as `location_geo_unavailable`.
pub(crate) struct UnavailableLocationGeoService;

impl UnavailableLocationGeoService {
    fn refusal() -> LocationGeoError {
        LocationGeoError::Unavailable { reason: "No map resolver is available on this host.".to_owned() }
    }
}

#[async_trait]
impl LocationGeoService for UnavailableLocationGeoService {
    async fn search_places(
        &self,
        _: &str,
        _: Option<LocationCoordinates>,
        _: usize,
    ) -> Result<Vec<LocationPlace>, LocationGeoError> {
        Err(Self::refusal())
    }

    async fn describe(&self, _: LocationCoordinates) -> Result<Option<LocationPlace>, LocationGeoError> {
        Err(Self::refusal())
    }

    async fn resolve(&self, _: &str) -> Result<LocationPlace, LocationGeoError> {
        Err(Self::refusal())
    }

    async fn road_path(
        &self,
        _: LocationCoordinates,
        _: &LocationPlace,
        _: LocationRoadTransport,
    ) -> Result<LocationRoadPath, LocationGeoError> {
        Err(Self::refusal())
    }
}

/// The devices as a trip uses them.
struct TripRuntime(Arc<DaemonRuntimeService>);

#[async_trait]
impl LocationTripRuntime for TripRuntime {
    async fn open_session(&self, device_id: &DeviceId, owner: &SessionOwnerRequest) -> TrailResult<OpenedSession> {
        self.0.open_session(device_id, owner).await
    }

    async fn set_trip_location(
        &self,
        coordinates: LocationCoordinates,
        place: Option<LocationPlace>,
        access: &DeviceSessionAccess,
    ) -> TrailResult<()> {
        self.0.set_location_using(access, coordinates, place, LocationAppliedProvenance::Trip).await
    }

    fn persist_applied_location(&self, access: &DeviceSessionAccess) {
        self.0.persist_applied_location(access);
    }
}

/// A trip whose first step is being applied.
struct Opening {
    epoch: u64,
    /// Closes when the open settled, holding why it failed when it did.
    settled: watch::Receiver<Option<String>>,
}

/// Held only between awaits.
#[derive(Default)]
struct Trips {
    controllers: HashMap<DeviceId, Arc<DaemonLocationTripController>>,
    /// The device's latest location action.
    epochs: HashMap<DeviceId, u64>,
    path_revisions: HashMap<DeviceId, u64>,
    opening: HashMap<DeviceId, Opening>,
}

pub(crate) struct Location {
    runtime: Arc<DaemonRuntimeService>,
    geo: Arc<dyn LocationGeoService>,
    places_file: PathBuf,
    places: Mutex<Option<Arc<LocationPlacesStore>>>,
    trips: Mutex<Trips>,
    /// Every status a trip takes, the source of the `locationTrip` topic.
    pub(crate) trip_states: Arc<DaemonDeviceStateBoard<LocationTripStatus>>,
    /// The road of each device's trip, the source of the `locationTripPath` topic.
    pub(crate) trip_paths: Arc<DaemonDeviceStateBoard<DaemonLocationTripPathState>>,
    /// The simulated location set or cleared through the daemon.
    changes: ChangeSignal<DeviceId>,
    places_changes: ChangeSignal<()>,
}

impl Location {
    pub(crate) fn new(
        runtime: Arc<DaemonRuntimeService>,
        geo: Arc<dyn LocationGeoService>,
        product_data_directory: &std::path::Path,
    ) -> Self {
        Self {
            runtime,
            geo,
            places_file: product_data_directory.join("location").join("places-v1.json"),
            places: Mutex::default(),
            trips: Mutex::default(),
            trip_states: Arc::new(DaemonDeviceStateBoard::new()),
            trip_paths: Arc::new(DaemonDeviceStateBoard::new()),
            changes: ChangeSignal::default(),
            places_changes: ChangeSignal::default(),
        }
    }

    /// A location set or cleared through this daemon on the device (any client), and every status
    /// of its trip, which moves the location.
    pub(crate) fn changes(&self, device_id: &DeviceId) -> EventStream<()> {
        let mut statuses = self.trip_states.changes(device_id);
        let (sender, steps) = event_stream(Buffering::Newest(1));
        let relayed = sender.clone();
        let relay = OwnedTask::spawn(async move {
            while statuses.next().await.is_some() {
                relayed.send(());
            }
            relayed.finish();
        });
        sender.on_termination(move |_| drop(relay));
        merged_signals(vec![self.changes.changes(Some(device_id.clone())), steps])
    }

    pub(crate) fn places_changes(&self) -> EventStream<()> {
        self.places_changes.changes(None)
    }

    /// The trip's status, then each change; `idle` before the device's first trip.
    pub(crate) fn trip_statuses(&self, device_id: &DeviceId) -> EventStream<LocationTripStatus> {
        first_then(&self.trip_states, device_id, status(LocationTripPhase::Idle))
    }

    pub(crate) fn trip_path_states(&self, device_id: &DeviceId) -> EventStream<DaemonLocationTripPathState> {
        first_then(&self.trip_paths, device_id, DaemonLocationTripPathState::EMPTY)
    }

    pub(crate) fn action_epoch(&self, device_id: &DeviceId) -> u64 {
        self.trips().epochs.get(device_id).copied().unwrap_or(0)
    }

    pub(crate) async fn set_location(
        &self,
        device_id: &DeviceId,
        coordinates: LocationCoordinates,
        place: Option<LocationPlace>,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<LocationMutationResult> {
        // A refused change may still have reached the device: tell the observers.
        let _told = self.notify_when_done(device_id);
        // The last action wins: a running trip ends first (its lease would refuse the change).
        let epoch = self.begin_action(device_id);
        self.end_trip(device_id, true).await;
        let described = match place {
            Some(place) => Some(place),
            None => self.described_place(coordinates).await,
        };
        // The reverse geocode can take seconds: a newer action may have taken over meanwhile.
        self.ensure_current(epoch, device_id)?;
        let result = self.runtime.set_location(device_id, coordinates, described.as_ref(), owner).await?;
        let remembered = match described {
            Some(place) => place,
            None => coordinate_place(coordinates)?,
        };
        self.remember(&remembered);
        Ok(result)
    }

    pub(crate) async fn clear_location(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<LocationMutationResult> {
        let _told = self.notify_when_done(device_id);
        // "Stop simulating" and "Use real location" are one call: the trip ends first.
        self.begin_action(device_id);
        self.end_trip(device_id, true).await;
        self.runtime.clear_location(device_id, owner).await
    }

    pub(crate) async fn current_location(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<LocationReadbackResult> {
        self.runtime.current_location(device_id, owner).await
    }

    pub(crate) async fn search_places(
        &self,
        query: &str,
        device_id: Option<&DeviceId>,
        limit: i64,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<Vec<LocationPlace>> {
        let trimmed = query.trim();
        if trimmed.is_empty() {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "The search query must not be empty.")
                .detail("field", "query"));
        }
        let bias = match device_id {
            Some(device_id) => self.search_bias(device_id, owner).await,
            None => None,
        };
        let limit = usize::try_from(limit.clamp(1, 10)).unwrap_or(1);
        self.geo.search_places(trimmed, bias, limit).await.map_err(|error| geo_failure(&error).1)
    }

    pub(crate) fn places(&self) -> TrailResult<LocationPlacesSnapshot> {
        Ok(self.places_store()?.snapshot())
    }

    pub(crate) fn upsert_place(&self, place: SavedLocationPlace) -> TrailResult<LocationPlacesSnapshot> {
        let _told = self.notify_places_when_done();
        self.places_store()?.upsert(place).map_err(|error| places_failure(&error))
    }

    pub(crate) fn delete_place(&self, id: Uuid) -> TrailResult<LocationPlacesSnapshot> {
        let _told = self.notify_places_when_done();
        self.places_store()?.remove_place(id).map_err(|error| places_failure(&error))
    }

    pub(crate) fn set_place_pinned(&self, id: Uuid, pinned: bool) -> TrailResult<LocationPlacesSnapshot> {
        let _told = self.notify_places_when_done();
        self.places_store()?.set_pinned(id, pinned, OffsetDateTime::now_utc()).map_err(|error| match error {
            LocationPlacesError::InvalidValue { field: "id", .. } => TrailError::new(
                TrailErrorCode::InvalidArgument,
                // As Foundation writes a UUID.
                format!("No saved place has the ID {}.", id.to_string().to_uppercase()),
            )
            .detail("field", "id"),
            other => places_failure(&other),
        })
    }

    pub(crate) async fn start_trip(
        self: &Arc<Self>,
        device_id: &DeviceId,
        destination: LocationTripDestination,
        mode: LocationTravelMode,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<LocationTripStatus> {
        let epoch = self.begin_action(device_id);
        let existing = self.controller(device_id);
        let origin = self.trip_origin(device_id, existing.as_deref(), owner).await?;
        self.ensure_current(epoch, device_id)?;

        let known = match &destination {
            LocationTripDestination::Place(place) => Some(place.clone()),
            _ => None,
        };
        match existing {
            Some(existing) => existing.begin_routing(known, mode, &owner.client_instance_id).await,
            None => self.trip_states.publish(
                LocationTripStatus {
                    owner_id: Some(owner.client_instance_id.clone()),
                    mode: Some(mode),
                    destination: known,
                    ..status(LocationTripPhase::Routing)
                },
                device_id,
            ),
        }

        let planned = LocationTripPlanner::new(self.geo.clone()).plan(origin, destination, mode).await;
        let path = match planned {
            Ok(path) => path,
            Err(error) => {
                self.ensure_current(epoch, device_id)?;
                let (reason, failure) = match &error {
                    LocationTripPlanError::Geo(geo) => geo_failure(geo),
                    LocationTripPlanError::Places(_) => (
                        LocationTripFailureReason::GeoUnavailable,
                        TrailError::new(TrailErrorCode::Internal, "The daemon could not plan the trip.")
                            .cause(TrailErrorCode::Internal),
                    ),
                };
                LOG.debug(
                    "Trip could not be planned",
                    &[("device", LogValue::id(device_id)), ("error.type", LogValue::error_type(&failure))],
                );
                self.publish_failure(reason, error.to_string(), device_id).await;
                return Err(failure);
            }
        };
        self.ensure_current(epoch, device_id)?;

        // The road goes out before the status that names its revision.
        let revision = {
            let mut trips = self.trips();
            let revision = trips.path_revisions.entry(device_id.clone()).or_default();
            *revision = revision.wrapping_add(1);
            *revision
        };
        let destination = path.destination.clone();
        self.trip_paths.publish(
            DaemonLocationTripPathState {
                path_revision: revision,
                points: path.points.clone(),
                destination: destination.clone(),
            },
            device_id,
        );
        let replaced = self.trips().controllers.remove(device_id);
        if let Some(replaced) = replaced {
            replaced.release();
        }
        self.ensure_current(epoch, device_id)?;

        // The first step takes the device's lease inside `open`. The open runs as its own task
        // that also settles its own supersession, so a teleport, clear or stop that arrives
        // meanwhile awaits it and finds the lease free: the last action wins without a lease
        // conflict.
        let (settle, settled) = watch::channel(None);
        self.trips().opening.insert(device_id.clone(), Opening { epoch, settled });
        let (location, device, opener) = (self.clone(), device_id.clone(), owner.clone());
        let opening = tokio::spawn(async move {
            let states = location.trip_states.clone();
            let publish: PublishLocationTrip = Arc::new(move |status, device| states.publish(status, device));
            let opened = DaemonLocationTripController::open(
                Arc::new(TripRuntime(location.runtime.clone())),
                device.clone(),
                &opener,
                path,
                Some(revision),
                publish,
                Arc::new(ContinuousRuntimeClock),
            )
            .await;
            let result = match opened {
                Ok(opened) => {
                    let opened = Arc::new(opened);
                    let current = {
                        let mut trips = location.trips();
                        let current = trips.epochs.get(&device) == Some(&epoch);
                        if current {
                            trips.controllers.insert(device.clone(), opened.clone());
                        }
                        current
                    };
                    if current {
                        Ok(Some(opened))
                    } else {
                        // Another client acted while the first step was being applied: it wins.
                        opened.close().await;
                        Ok(None)
                    }
                }
                Err(error) => {
                    settle.send_replace(Some(error.to_string()));
                    Err(error)
                }
            };
            drop(settle);
            result
        });
        let opened = opening.await;
        self.clear_opening(epoch, device_id);
        let controller = match opened {
            Ok(Ok(Some(controller))) => controller,
            Ok(Ok(None)) => return Err(superseded(device_id)),
            Ok(Err(error)) => return Err(self.open_failed(epoch, device_id, mode, destination, error)),
            Err(join) => {
                LOG.error("Trip open task failed", &[("cause", LogValue::error(&join))]);
                return Err(internal());
            }
        };
        if let Some(destination) = &destination {
            self.remember(destination);
        }
        Ok(controller.status())
    }

    pub(crate) async fn trip_status(&self, device_id: &DeviceId) -> LocationTripStatus {
        let Some(controller) = self.controller(device_id) else {
            // Same source as the `locationTrip` topic: a start that failed leaves no controller
            // but does leave `failed` here.
            return self.trip_states.latest(device_id).unwrap_or_else(|| status(LocationTripPhase::Idle));
        };
        let status = controller.status();
        if is_terminal(status.phase) {
            controller.close().await;
            self.forget_controller(device_id, &controller);
        }
        status
    }

    pub(crate) async fn control_trip(
        &self,
        device_id: &DeviceId,
        control: DaemonLocationTripControl,
    ) -> TrailResult<LocationTripStatus> {
        let stops = control == DaemonLocationTripControl::Stop;
        if stops {
            // Ends a trip still being planned too: its planner finds the count moved and stops.
            self.begin_action(device_id);
            self.await_opening(device_id).await;
        }
        let Some(controller) = self.controller(device_id) else {
            if stops
                && let Some(latest) = self.trip_states.latest(device_id)
                && latest.phase == LocationTripPhase::Routing
            {
                let stopped = stopped(latest);
                self.trip_states.publish(stopped.clone(), device_id);
                return Ok(stopped);
            }
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Location trip is not active for the selected device.",
            )
            .detail("deviceId", device_id.as_str()));
        };
        if stops {
            // Stop on a trip that already ended is a no-op: report where it stands and reap it.
            let current = controller.status();
            if is_terminal(current.phase) {
                controller.close().await;
                self.forget_controller(device_id, &controller);
                return Ok(current);
            }
        }
        let status = controller.control(control).await.map_err(|error| {
            LOG.debug(
                "Trip refused a control",
                &[("device", LogValue::id(device_id)), ("cause", LogValue::error(&error))],
            );
            internal()
        })?;
        if is_terminal(status.phase) {
            self.forget_controller(device_id, &controller);
        }
        Ok(status)
    }

    fn trips(&self) -> MutexGuard<'_, Trips> {
        self.trips.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn controller(&self, device_id: &DeviceId) -> Option<Arc<DaemonLocationTripController>> {
        self.trips().controllers.get(device_id).cloned()
    }

    /// Removes `controller`, unless a newer trip already took its place.
    fn forget_controller(&self, device_id: &DeviceId, controller: &Arc<DaemonLocationTripController>) {
        let mut trips = self.trips();
        if trips.controllers.get(device_id).is_some_and(|held| Arc::ptr_eq(held, controller)) {
            trips.controllers.remove(device_id);
        }
    }

    fn begin_action(&self, device_id: &DeviceId) -> u64 {
        let mut trips = self.trips();
        let epoch = trips.epochs.entry(device_id.clone()).or_default();
        *epoch = epoch.wrapping_add(1);
        *epoch
    }

    fn is_current(&self, epoch: u64, device_id: &DeviceId) -> bool {
        self.trips().epochs.get(device_id) == Some(&epoch)
    }

    fn ensure_current(&self, epoch: u64, device_id: &DeviceId) -> TrailResult<()> {
        if self.is_current(epoch, device_id) { Ok(()) } else { Err(superseded(device_id)) }
    }

    /// Waits for the device's trip whose first step is being applied (it holds the lease until it
    /// settles), so the caller, which has already moved the epoch, finds the lease free.
    async fn await_opening(&self, device_id: &DeviceId) {
        let pending = self.trips().opening.get(device_id).map(|opening| (opening.epoch, opening.settled.clone()));
        let Some((epoch, mut settled)) = pending else { return };
        // The channel closes when the open settled.
        while settled.changed().await.is_ok() {}
        if let Some(failure) = settled.borrow().as_ref() {
            LOG.debug(
                "Trip first step failed while another action replaced it",
                &[("device", LogValue::id(device_id)), ("cause", LogValue::private(failure.as_str()))],
            );
        }
        self.clear_opening(epoch, device_id);
    }

    fn clear_opening(&self, epoch: u64, device_id: &DeviceId) {
        let mut trips = self.trips();
        if trips.opening.get(device_id).is_some_and(|opening| opening.epoch == epoch) {
            trips.opening.remove(device_id);
        }
    }

    /// Ends the device's trip where it is and releases its lease (also while its road is still
    /// being traced). `clearing_path` empties the road topic: a teleport or a clear leaves no trip
    /// to draw, while a stop keeps the road it stopped on.
    async fn end_trip(&self, device_id: &DeviceId, clearing_path: bool) {
        self.await_opening(device_id).await;
        let controller = self.trips().controllers.remove(device_id);
        match controller {
            Some(controller) => controller.close().await,
            None => {
                if let Some(latest) = self.trip_states.latest(device_id)
                    && latest.phase == LocationTripPhase::Routing
                {
                    self.trip_states.publish(stopped(latest), device_id);
                }
            }
        }
        if clearing_path {
            self.trip_paths.publish(DaemonLocationTripPathState::EMPTY, device_id);
        }
    }

    /// `failed` for a trip that could not be planned: through the controller that still holds the
    /// lease, else straight to the topic's source.
    async fn publish_failure(&self, reason: LocationTripFailureReason, description: String, device_id: &DeviceId) {
        match self.controller(device_id) {
            Some(controller) => {
                controller.fail(reason, Some(description)).await;
                self.forget_controller(device_id, &controller);
            }
            None => {
                let routing = self.trip_states.latest(device_id);
                self.trip_states.publish(
                    LocationTripStatus {
                        mode: routing.as_ref().and_then(|status| status.mode),
                        destination: routing.and_then(|status| status.destination),
                        failure_reason: Some(reason),
                        failure_description: Some(description),
                        ..status(LocationTripPhase::Failed)
                    },
                    device_id,
                );
            }
        }
    }

    /// What the caller of a trip whose first step failed is told, after publishing it.
    fn open_failed(
        &self,
        epoch: u64,
        device_id: &DeviceId,
        mode: LocationTravelMode,
        destination: Option<LocationPlace>,
        error: LocationTripStartError,
    ) -> TrailError {
        LOG.debug(
            "Trip could not start on the device",
            &[("device", LogValue::id(device_id)), ("cause", LogValue::error(&error))],
        );
        if !self.is_current(epoch, device_id) {
            return superseded(device_id);
        }
        if self.trip_states.latest(device_id).is_some_and(|status| status.phase == LocationTripPhase::Routing) {
            self.trip_states.publish(
                LocationTripStatus {
                    mode: Some(mode),
                    destination,
                    failure_reason: Some(LocationTripFailureReason::Device),
                    failure_description: Some(error.to_string()),
                    ..status(LocationTripPhase::Failed)
                },
                device_id,
            );
        }
        self.trip_paths.publish(DaemonLocationTripPathState::EMPTY, device_id);
        match error {
            LocationTripStartError::Device(error) => error,
            LocationTripStartError::InvalidTrip(_) | LocationTripStartError::Superseded => internal(),
        }
    }

    /// Where a trip starts: the running trip's position (a new destination re-traces from where the
    /// device is), else the applied location. No position at all is `location_origin_unknown`.
    async fn trip_origin(
        &self,
        device_id: &DeviceId,
        existing: Option<&DaemonLocationTripController>,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<LocationCoordinates> {
        if let Some(existing) = existing {
            let status = existing.status();
            if matches!(status.phase, LocationTripPhase::Playing | LocationTripPhase::Paused)
                && let Some(position) = status.current_coordinates
            {
                return Ok(position);
            }
        }
        match self.current_location(device_id, owner).await {
            Ok(readback) => {
                if let Some(coordinates) = readback.state.coordinates() {
                    return Ok(coordinates);
                }
            }
            // The device reports no position and Trail applied none in this Session.
            Err(error) if error.code == TrailErrorCode::CapabilityUnavailable => LOG.debug(
                "Trip origin unknown",
                &[("device", LogValue::id(device_id)), ("error.type", LogValue::error_type(&error))],
            ),
            Err(error) => return Err(error),
        }
        Err(TrailError::new(TrailErrorCode::InvalidArgument, "Set a location before starting a trip.")
            .detail("deviceId", device_id.as_str())
            .detail("reason", "location_origin_unknown"))
    }

    async fn search_bias(&self, device_id: &DeviceId, owner: &SessionOwnerRequest) -> Option<LocationCoordinates> {
        if let Some(position) = self.trip_states.latest(device_id).and_then(|status| status.current_coordinates) {
            return Some(position);
        }
        match self.current_location(device_id, owner).await {
            Ok(readback) => readback.state.coordinates(),
            Err(error) => {
                // No position to bias with (nothing applied, device busy): search without one.
                LOG.debug(
                    "Search runs without a position bias",
                    &[("device", LogValue::id(device_id)), ("error.type", LogValue::error_type(&error))],
                );
                None
            }
        }
    }

    /// The resolver's description of a point a client teleported to without a name, so recents
    /// and the applied state are titled the same for every client.
    async fn described_place(&self, coordinates: LocationCoordinates) -> Option<LocationPlace> {
        match self.geo.describe(coordinates).await {
            Ok(described) => described,
            Err(error) => {
                LOG.debug(
                    "Could not describe the teleport point; keeping its coordinates",
                    &[("cause", LogValue::error(&error))],
                );
                None
            }
        }
    }

    fn places_store(&self) -> TrailResult<Arc<LocationPlacesStore>> {
        let mut places = self.places.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(store) = places.as_ref() {
            return Ok(store.clone());
        }
        let store = LocationPlacesStore::new(&self.places_file).map_err(|error| places_failure(&error))?;
        Ok(places.insert(Arc::new(store)).clone())
    }

    /// Records the place as a recent; a places file that cannot be written never fails the
    /// teleport or trip.
    fn remember(&self, place: &LocationPlace) {
        let remembered = self.places_store().map(|store| store.remember(place, OffsetDateTime::now_utc()));
        match remembered {
            Ok(Ok(_)) => self.places_changes.notify(&()),
            Ok(Err(error)) => {
                LOG.debug("Could not remember the place as a recent", &[("cause", LogValue::error(&error))]);
            }
            Err(error) => {
                LOG.debug("Could not remember the place as a recent", &[("cause", LogValue::error(&error))]);
            }
        }
    }

    fn notify_when_done(&self, device_id: &DeviceId) -> OnDrop<impl FnOnce()> {
        let (changes, device_id) = (self.changes.clone(), device_id.clone());
        OnDrop::new(move || changes.notify(&device_id))
    }

    fn notify_places_when_done(&self) -> OnDrop<impl FnOnce()> {
        let changes = self.places_changes.clone();
        OnDrop::new(move || changes.notify(&()))
    }
}

#[async_trait]
impl DaemonFeature for Location {
    fn blocks_retirement(&self) -> bool {
        let controllers = {
            let trips = self.trips();
            if !trips.opening.is_empty() {
                return true;
            }
            trips.controllers.values().cloned().collect::<Vec<_>>()
        };
        controllers.iter().any(|controller| !is_terminal(controller.status().phase))
    }

    /// A trip still applying its first step is superseded and awaited, then the road is dropped.
    async fn release_device(&self, transition: &DeviceTransition) {
        let device_id = &transition.device_id;
        self.begin_action(device_id);
        self.await_opening(device_id).await;
        let controller = self.trips().controllers.remove(device_id);
        self.trip_paths.publish(DaemonLocationTripPathState::EMPTY, device_id);
        if let Some(controller) = controller {
            controller.close().await;
        }
    }

    async fn shutdown(&self) {
        let controllers: Vec<_> = self.trips().controllers.drain().map(|(_, controller)| controller).collect();
        join_all(controllers.iter().map(|controller| controller.close())).await;
    }
}

/// The board's value for the device, or `first` before anything was published, then each change.
fn first_then<V: Clone + PartialEq + Send + 'static>(
    board: &DaemonDeviceStateBoard<V>,
    device_id: &DeviceId,
    first: V,
) -> EventStream<V> {
    let mut changes = board.changes(device_id);
    let never_published = board.latest(device_id).is_none();
    let (sender, values) = event_stream(Buffering::Newest(1));
    if never_published {
        sender.send(first);
    }
    let relayed = sender.clone();
    let relay = OwnedTask::spawn(async move {
        while let Some(value) = changes.next().await {
            relayed.send(value);
        }
        relayed.finish();
    });
    sender.on_termination(move |_| drop(relay));
    values
}

/// A status with nothing but its phase.
fn status(phase: LocationTripPhase) -> LocationTripStatus {
    LocationTripStatus {
        phase,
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
    }
}

fn stopped(routing: LocationTripStatus) -> LocationTripStatus {
    LocationTripStatus { mode: routing.mode, destination: routing.destination, ..status(LocationTripPhase::Stopped) }
}

fn is_terminal(phase: LocationTripPhase) -> bool {
    matches!(phase, LocationTripPhase::Completed | LocationTripPhase::Failed | LocationTripPhase::Stopped)
}

/// A point with no name: its coordinates are the name (data, not localized text).
fn coordinate_place(coordinates: LocationCoordinates) -> TrailResult<LocationPlace> {
    let name = format!("{:.5}, {:.5}", coordinates.latitude, coordinates.longitude);
    LocationPlace::new(&name, None, coordinates, None).map_err(|error| places_failure(&error))
}

fn superseded(device_id: &DeviceId) -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "Another client changed the simulated location first.")
        .detail("deviceId", device_id.as_str())
        .detail("reason", "location_superseded")
}

fn internal() -> TrailError {
    TrailError::new(TrailErrorCode::Internal, "The daemon could not complete the operation.")
        .cause(TrailErrorCode::Internal)
}

fn places_failure(error: &LocationPlacesError) -> TrailError {
    LOG.debug("Saved places refused an operation", &[("cause", LogValue::error(error))]);
    internal()
}

fn geo_failure(error: &LocationGeoError) -> (LocationTripFailureReason, TrailError) {
    let refusal = |code, message: &str, reason: &str| TrailError::new(code, message).detail("reason", reason);
    match error {
        LocationGeoError::NoRoute => (
            LocationTripFailureReason::NoRoute,
            refusal(
                TrailErrorCode::InvalidArgument,
                "No road connects the simulated position to the destination.",
                "location_no_route",
            ),
        ),
        LocationGeoError::PlaceNotFound => (
            LocationTripFailureReason::PlaceNotFound,
            refusal(
                TrailErrorCode::InvalidArgument,
                "The destination place was not found.",
                "location_place_not_found",
            ),
        ),
        LocationGeoError::Throttled => (
            LocationTripFailureReason::GeoUnavailable,
            refusal(
                TrailErrorCode::CapabilityUnavailable,
                "The map service is throttling requests; try again in a moment.",
                "location_geo_throttled",
            )
            .retryable(true),
        ),
        LocationGeoError::Unavailable { .. } => (
            LocationTripFailureReason::GeoUnavailable,
            refusal(
                TrailErrorCode::CapabilityUnavailable,
                "The map service is unavailable.",
                "location_geo_unavailable",
            )
            .retryable(true),
        ),
    }
}

#[cfg(test)]
mod failed_start_read_tests {
    use super::*;
    use trail_base::DeviceNamespace;
    use trail_daemon_runtime::DaemonRuntimeServiceConfiguration;
    use trail_session::testing::FakeSessionAdapter;

    #[tokio::test]
    async fn a_start_that_failed_leaves_no_controller_yet_the_read_reports_the_failed_status() {
        let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "trip-read").unwrap();
        let runtime = DaemonRuntimeService::new(DaemonRuntimeServiceConfiguration::new(
            "daemon-trip-read",
            vec![Arc::new(FakeSessionAdapter::new(Vec::new()))],
        ))
        .unwrap();
        let directory = tempfile::tempdir().unwrap();
        let location = Location::new(runtime, Arc::new(UnavailableLocationGeoService), directory.path());

        assert_eq!(location.trip_status(&device_id).await.phase, LocationTripPhase::Idle);

        let mut failed = status(LocationTripPhase::Failed);
        failed.failure_description = Some("start failed".to_owned());
        location.trip_states.publish(failed.clone(), &device_id);

        let read = location.trip_status(&device_id).await;
        assert_eq!(read, failed);
        assert_eq!(location.trip_states.latest(&device_id), Some(read));
    }
}
