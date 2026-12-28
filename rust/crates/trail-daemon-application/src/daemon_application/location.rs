//! Simulated location, saved places and road trips.

use trail_base::{DeviceId, EventStream, TrailResult};
use trail_daemon_runtime::DaemonDeviceStateBoard;
use trail_daemon_services::{DaemonLocationTripControl, DaemonLocationTripPathState};
use trail_location::{
    LocationCoordinates, LocationMutationResult, LocationPlace, LocationPlacesSnapshot, LocationReadbackResult,
    LocationTravelMode, LocationTripDestination, LocationTripStatus, SavedLocationPlace,
};
use trail_runtime::SessionOwnerRequest;
use uuid::Uuid;

use super::DaemonApplication;
use crate::platform_signals::{FAILURE_RETRY, merged_with_platform_signal};
use trail_base::DeviceNamespace;

impl DaemonApplication {
    pub async fn set_location(
        &self,
        device_id: &DeviceId,
        coordinates: LocationCoordinates,
        place: Option<LocationPlace>,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<LocationMutationResult> {
        self.require_admission()?;
        self.location.set_location(device_id, coordinates, place, owner).await
    }

    pub async fn clear_location(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<LocationMutationResult> {
        self.require_admission()?;
        self.location.clear_location(device_id, owner).await
    }

    pub async fn current_location(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<LocationReadbackResult> {
        self.require_admission()?;
        self.location.current_location(device_id, owner).await
    }

    pub async fn search_location_places(
        &self,
        query: &str,
        device_id: Option<&DeviceId>,
        limit: i64,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<Vec<LocationPlace>> {
        self.require_admission()?;
        self.location.search_places(query, device_id, limit, owner).await
    }

    pub fn location_places(&self) -> TrailResult<LocationPlacesSnapshot> {
        self.require_admission()?;
        self.location.places()
    }

    pub fn upsert_location_place(&self, place: SavedLocationPlace) -> TrailResult<LocationPlacesSnapshot> {
        self.require_admission()?;
        self.location.upsert_place(place)
    }

    pub fn delete_location_place(&self, id: Uuid) -> TrailResult<LocationPlacesSnapshot> {
        self.require_admission()?;
        self.location.delete_place(id)
    }

    pub fn set_location_place_pinned(&self, id: Uuid, pinned: bool) -> TrailResult<LocationPlacesSnapshot> {
        self.require_admission()?;
        self.location.set_place_pinned(id, pinned)
    }

    pub async fn start_location_trip(
        &self,
        device_id: &DeviceId,
        destination: LocationTripDestination,
        mode: LocationTravelMode,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<LocationTripStatus> {
        let _work = self.admit_work()?;
        self.location.start_trip(device_id, destination, mode, owner).await
    }

    pub async fn location_trip(&self, device_id: &DeviceId) -> TrailResult<LocationTripStatus> {
        self.require_admission()?;
        Ok(self.location.trip_status(device_id).await)
    }

    pub async fn control_location_trip(
        &self,
        device_id: &DeviceId,
        control: DaemonLocationTripControl,
    ) -> TrailResult<LocationTripStatus> {
        self.require_admission()?;
        self.location.control_trip(device_id, control).await
    }

    /// The `location` topic's signal: this daemon's own changes and trip steps, plus the device's
    /// own fix moving (Android Emulator: the Runner's GPS push). The iOS Simulator cannot read its
    /// location back, so it has no platform source to open.
    pub fn observe_location_changes(&self, device_id: &DeviceId, owner: &SessionOwnerRequest) -> EventStream<()> {
        let own = self.location.changes(device_id);
        if device_id.namespace() != DeviceNamespace::AndroidEmulator {
            return own;
        }
        let (runtime, device, owner) = (self.runtime.clone(), device_id.clone(), owner.clone());
        merged_with_platform_signal(own, device_id, "Location", FAILURE_RETRY, move || {
            let (runtime, device, owner) = (runtime.clone(), device.clone(), owner.clone());
            async move { runtime.observe_device_location_changes(&device, &owner).await }
        })
    }

    /// A signal after each change of the saved places made through this daemon.
    pub fn location_places_changes(&self) -> EventStream<()> {
        self.location.places_changes()
    }

    /// The device's trip status, then each change.
    pub fn observe_location_trip(&self, device_id: &DeviceId) -> EventStream<LocationTripStatus> {
        self.location.trip_statuses(device_id)
    }

    /// The road of the device's trip, then each change.
    pub fn observe_location_trip_path(&self, device_id: &DeviceId) -> EventStream<DaemonLocationTripPathState> {
        self.location.trip_path_states(device_id)
    }

    /// The trip player's status board, for a test that plays the player.
    #[doc(hidden)]
    pub fn location_trip_states(&self) -> &DaemonDeviceStateBoard<LocationTripStatus> {
        &self.location.trip_states
    }

    #[doc(hidden)]
    pub fn location_trip_path_board(&self) -> &DaemonDeviceStateBoard<DaemonLocationTripPathState> {
        &self.location.trip_paths
    }

    /// The device's latest location action, for a test that orders two of them.
    #[doc(hidden)]
    pub fn location_action_epoch(&self, device_id: &DeviceId) -> u64 {
        self.location.action_epoch(device_id)
    }
}
