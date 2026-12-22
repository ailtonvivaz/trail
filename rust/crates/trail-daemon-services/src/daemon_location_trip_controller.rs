//! Owns the Session lease for one active trip. The lease remains alive until the trip reaches a
//! terminal phase, any client stops or replaces it, or daemon/device teardown closes it.
//!
//! Every status the player takes is published (the `locationTrip` observation topic) and drives
//! the terminal release: nothing here reads the player on a timer.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};

use async_trait::async_trait;
use tokio::sync::watch;
use trail_base::{DeviceId, OwnedTask, SharedClock, TrailResult};
use trail_location::{
    LocationCoordinates, LocationPlace, LocationTravelMode, LocationTripFailureReason, LocationTripPath,
    LocationTripPhase, LocationTripPlayer, LocationTripPlayerError, LocationTripPositionSink, LocationTripStartError,
    LocationTripStatus,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::SessionOwnerRequest;
use trail_session::DeviceSessionAccess;

use crate::daemon_application_models::OpenedSession;

static LOG: Logger = Logger::new(Area::Daemon, "location-trip");

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum DaemonLocationTripControl {
    Pause,
    Resume,
    /// Another travel mode for the running trip: only the speed, from the next step.
    Configure {
        mode: LocationTravelMode,
    },
    Stop,
}

/// What a trip needs of the daemon's devices.
#[async_trait]
pub trait LocationTripRuntime: Send + Sync {
    async fn open_session(&self, device_id: &DeviceId, owner: &SessionOwnerRequest) -> TrailResult<OpenedSession>;
    /// Moves the device to one step of a trip.
    async fn set_trip_location(
        &self,
        coordinates: LocationCoordinates,
        place: Option<LocationPlace>,
        access: &DeviceSessionAccess,
    ) -> TrailResult<()>;
    /// Writes the position last applied through `access` to disk.
    fn persist_applied_location(&self, access: &DeviceSessionAccess);
}

/// Takes every status of a device's trip.
pub type PublishLocationTrip = Arc<dyn Fn(LocationTripStatus, &DeviceId) + Send + Sync>;

struct PositionSink {
    runtime: Arc<dyn LocationTripRuntime>,
    access: DeviceSessionAccess,
}

#[async_trait]
impl LocationTripPositionSink for PositionSink {
    async fn set_location(&self, coordinates: LocationCoordinates, place: Option<LocationPlace>) -> TrailResult<()> {
        self.runtime.set_trip_location(coordinates, place, &self.access).await
    }
}

struct Lease {
    runtime: Arc<dyn LocationTripRuntime>,
    session: OpenedSession,
    closed: AtomicBool,
}

impl Lease {
    /// Trip steps stay in memory; the position it pauses or ends on goes to disk.
    fn persist_position(&self) {
        if !self.closed.load(Ordering::Acquire) {
            self.runtime.persist_applied_location(self.session.handle.access());
        }
    }

    fn release(&self) {
        if self.closed.load(Ordering::Acquire) {
            return;
        }
        self.persist_position();
        if !self.closed.swap(true, Ordering::AcqRel) {
            self.session.handle.close();
        }
    }
}

pub struct DaemonLocationTripController {
    pub device_id: DeviceId,
    pub owner_id: String,
    player: LocationTripPlayer,
    lease: Arc<Lease>,
    monitor: Mutex<Option<OwnedTask<()>>>,
}

impl DaemonLocationTripController {
    #[allow(clippy::too_many_arguments, reason = "one trip is described by all of them")]
    pub async fn open(
        runtime: Arc<dyn LocationTripRuntime>,
        device_id: DeviceId,
        owner: &SessionOwnerRequest,
        path: LocationTripPath,
        path_revision: Option<u64>,
        publish: PublishLocationTrip,
        clock: SharedClock,
    ) -> Result<Self, LocationTripStartError> {
        let session = runtime.open_session(&device_id, owner).await.map_err(LocationTripStartError::Device)?;
        // Latest phase only: the terminal phase is the last one a run takes, so it is never lost.
        let (phase, phases) = watch::channel(LocationTripPhase::Idle);
        let sink = PositionSink { runtime: runtime.clone(), access: session.handle.access().clone() };
        let published = device_id.clone();
        let player = LocationTripPlayer::with_listener(Arc::new(sink), clock, move |status| {
            let taken = status.phase;
            publish(status, &published);
            phase.send_replace(taken);
        });
        if let Err(error) = player.start(path, &owner.client_instance_id, path_revision).await {
            session.handle.close();
            return Err(error);
        }
        let lease = Arc::new(Lease { runtime, session, closed: AtomicBool::new(false) });
        let monitor = OwnedTask::spawn(monitor(lease.clone(), device_id.clone(), phases));
        Ok(Self {
            device_id,
            owner_id: owner.client_instance_id.clone(),
            player,
            lease,
            monitor: Mutex::new(Some(monitor)),
        })
    }

    pub fn status(&self) -> LocationTripStatus {
        self.player.status()
    }

    /// Any client may control the trip (one trip per device, the last action wins); `owner_id`
    /// only says who started it.
    pub async fn control(
        &self,
        control: DaemonLocationTripControl,
    ) -> Result<LocationTripStatus, LocationTripPlayerError> {
        match control {
            DaemonLocationTripControl::Pause => self.player.pause().await?,
            DaemonLocationTripControl::Resume => self.player.resume()?,
            DaemonLocationTripControl::Configure { mode } => {
                self.player.configure(mode)?;
            }
            DaemonLocationTripControl::Stop => {
                self.player.stop().await?;
                self.finish();
            }
        }
        Ok(self.player.status())
    }

    /// A new trip replaces this one: publishes `routing` (the road is being traced) without
    /// stopping the device where it is, so clients never see a `stopped` between the two trips.
    pub async fn begin_routing(&self, destination: Option<LocationPlace>, mode: LocationTravelMode, owner_id: &str) {
        self.player.mark_routing(destination, Some(mode), Some(owner_id)).await;
    }

    /// The new trip could not be planned: publishes `failed` (the terminal phase releases the
    /// lease).
    pub async fn fail(&self, reason: LocationTripFailureReason, description: Option<String>) {
        self.player.mark_failed(reason, description).await;
    }

    /// Gives the Session back without publishing a status: the caller has published the next one
    /// (the replacing trip's first step).
    pub fn release(&self) {
        self.finish();
    }

    pub async fn close(&self) {
        if self.lease.closed.load(Ordering::Acquire) {
            return;
        }
        if matches!(
            self.player.status().phase,
            LocationTripPhase::Routing | LocationTripPhase::Playing | LocationTripPhase::Paused
        ) && let Err(error) = self.player.stop().await
        {
            LOG.debug(
                "Failed to stop Location trip during teardown",
                &[("device", LogValue::id(&self.device_id)), ("error.type", LogValue::error(&error))],
            );
        }
        self.finish();
    }

    fn finish(&self) {
        // Dropping the monitor cancels it; its release never stops halfway.
        self.monitor.lock().unwrap_or_else(PoisonError::into_inner).take();
        self.lease.release();
    }
}

/// Releases the Session as soon as the player reports a terminal phase.
async fn monitor(lease: Arc<Lease>, device_id: DeviceId, mut phases: watch::Receiver<LocationTripPhase>) {
    while phases.changed().await.is_ok() {
        let phase = *phases.borrow_and_update();
        match phase {
            LocationTripPhase::Completed | LocationTripPhase::Failed | LocationTripPhase::Stopped => {
                lease.release();
                return;
            }
            LocationTripPhase::Paused => lease.persist_position(),
            LocationTripPhase::Idle | LocationTripPhase::Routing | LocationTripPhase::Playing => {}
        }
    }
    LOG.debug("Location trip phase stream ended before a terminal phase", &[("device.id", LogValue::id(&device_id))]);
}
