//! The long-lived owners of devices, by the connection that holds each.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use tokio::sync::watch;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::{
    LogFollowController, ScreenStreamController, SessionHoldController, SessionHoldReleaseReason,
};

/// Something that keeps a device's Session in use for as long as its client wants it: a Session
/// hold, a log follow, a screen stream, an observation.
#[async_trait]
pub trait DeviceOccupant: Send + Sync {
    fn device_id(&self) -> &DeviceId;

    /// Whether it lives through a restart that keeps the Session.
    fn outlives_restart(&self) -> bool {
        false
    }

    async fn end(&self, reason: SessionHoldReleaseReason);
}

#[async_trait]
impl DeviceOccupant for SessionHoldController {
    fn device_id(&self) -> &DeviceId {
        &self.snapshot.device_id
    }

    fn outlives_restart(&self) -> bool {
        true
    }

    async fn end(&self, reason: SessionHoldReleaseReason) {
        self.close(reason).await;
    }
}

#[async_trait]
impl DeviceOccupant for LogFollowController {
    fn device_id(&self) -> &DeviceId {
        &self.snapshot.device_id
    }

    async fn end(&self, reason: SessionHoldReleaseReason) {
        self.close(reason).await;
    }
}

#[async_trait]
impl DeviceOccupant for ScreenStreamController {
    fn device_id(&self) -> &DeviceId {
        &self.identity.device_id
    }

    fn outlives_restart(&self) -> bool {
        true
    }

    async fn end(&self, reason: SessionHoldReleaseReason) {
        self.close(reason).await;
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum OpeningPhase {
    Opening,
    Terminated,
    Complete,
}

/// A device still being opened for a connection. A transition of the device or the daemon's
/// shutdown ends it like any other owner: it is told to stop, and its end awaited, so whatever it
/// opened late is closed before the device's Session goes away.
struct Opening {
    device_id: DeviceId,
    outlives_restart: bool,
    phase: watch::Sender<OpeningPhase>,
}

impl Opening {
    fn terminate(&self) {
        self.phase.send_if_modified(|phase| {
            let ends = *phase == OpeningPhase::Opening;
            if ends {
                *phase = OpeningPhase::Terminated;
            }
            ends
        });
    }

    fn is_terminated(&self) -> bool {
        *self.phase.borrow() == OpeningPhase::Terminated
    }

    async fn reached(&self, awaited: OpeningPhase) {
        let mut phase = self.phase.subscribe();
        // Fails only when the sender is gone, which this opening owns.
        let _reached = phase.wait_for(|phase| *phase == awaited).await;
    }
}

#[async_trait]
impl DeviceOccupant for Opening {
    fn device_id(&self) -> &DeviceId {
        &self.device_id
    }

    fn outlives_restart(&self) -> bool {
        self.outlives_restart
    }

    async fn end(&self, _reason: SessionHoldReleaseReason) {
        self.terminate();
        self.reached(OpeningPhase::Complete).await;
    }
}

#[derive(Default)]
struct State {
    /// Connections whose device is still being opened, with the opening when something else may
    /// have to end it.
    pending: HashMap<String, Option<Arc<Opening>>>,
    bound: HashMap<String, Arc<dyn DeviceOccupant>>,
    draining: bool,
}

/// One connection holds one device at most. A connection reserves its place before the device
/// opens, so two requests with one identifier cannot both succeed, and takes it only while the
/// daemon still admits work.
#[derive(Clone, Default)]
pub struct DeviceOccupants {
    state: Arc<Mutex<State>>,
}

/// A connection's place while its device opens; dropping it gives the place back.
pub struct PendingOccupant {
    occupants: DeviceOccupants,
    connection_id: String,
    opening: Option<Arc<Opening>>,
    taken: bool,
}

impl DeviceOccupants {
    pub fn new() -> Self {
        Self::default()
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Reserves the place of `connection_id`; `taken_message` answers one already in use.
    pub fn reserve(&self, connection_id: &str, taken_message: &str) -> TrailResult<PendingOccupant> {
        self.take_place(connection_id, None, taken_message)
    }

    /// [`reserve`](Self::reserve) for a device whose opening may take long: a transition of
    /// `device_id`, the daemon's shutdown or [`terminate_pending`](Self::terminate_pending) ends
    /// it, told through [`PendingOccupant::terminated`].
    pub fn reserve_opening(
        &self,
        connection_id: &str,
        device_id: &DeviceId,
        outlives_restart: bool,
        taken_message: &str,
    ) -> TrailResult<PendingOccupant> {
        let phase = watch::Sender::new(OpeningPhase::Opening);
        let opening = Arc::new(Opening { device_id: device_id.clone(), outlives_restart, phase });
        self.take_place(connection_id, Some(opening), taken_message)
    }

    fn take_place(
        &self,
        connection_id: &str,
        opening: Option<Arc<Opening>>,
        taken_message: &str,
    ) -> TrailResult<PendingOccupant> {
        let mut state = self.state();
        if state.bound.contains_key(connection_id) || state.pending.contains_key(connection_id) {
            return Err(
                TrailError::new(TrailErrorCode::InvalidArgument, taken_message).detail("connectionId", connection_id)
            );
        }
        state.pending.insert(connection_id.to_owned(), opening.clone());
        Ok(PendingOccupant { occupants: self.clone(), connection_id: connection_id.to_owned(), opening, taken: false })
    }

    /// Ends the opening of `connection_id`, whose client went away. False when it opens nothing.
    pub fn terminate_pending(&self, connection_id: &str) -> bool {
        let opening = self.state().pending.get(connection_id).cloned().flatten();
        opening.inspect(|opening| opening.terminate()).is_some()
    }

    /// Lets go of a connection's place once its owner closed.
    pub fn remove(&self, connection_id: &str) {
        let removed = self.state().bound.remove(connection_id);
        drop(removed);
    }

    /// The owners of `device_id` that a transition ends.
    pub fn of_device(&self, device_id: &DeviceId, keeps_session: bool) -> Vec<Arc<dyn DeviceOccupant>> {
        let mut occupants = self.state().occupants();
        occupants
            .retain(|occupant| occupant.device_id() == device_id && !(keeps_session && occupant.outlives_restart()));
        occupants
    }

    /// Admits nothing more and returns every owner there is.
    pub fn drain(&self) -> Vec<Arc<dyn DeviceOccupant>> {
        let mut state = self.state();
        state.draining = true;
        state.occupants()
    }

    pub fn count(&self) -> usize {
        self.state().bound.len()
    }

    pub(crate) fn has_connections(&self) -> bool {
        let state = self.state();
        !state.pending.is_empty() || !state.bound.is_empty()
    }
}

impl State {
    fn occupants(&self) -> Vec<Arc<dyn DeviceOccupant>> {
        let opening = self.pending.values().flatten().map(|opening| opening.clone() as Arc<dyn DeviceOccupant>);
        self.bound.values().cloned().chain(opening).collect()
    }
}

impl PendingOccupant {
    /// Gives the opened device to the connection. The place comes back when something ended the
    /// opening or the daemon stopped admitting work meanwhile: the caller closes what it opened,
    /// and whoever waits for this opening goes on once the place is dropped.
    pub fn bind(mut self, occupant: Arc<dyn DeviceOccupant>) -> Result<(), Self> {
        {
            let mut state = self.occupants.state();
            if state.draining || self.opening.as_ref().is_some_and(|opening| opening.is_terminated()) {
                drop(state);
                return Err(self);
            }
            state.pending.remove(&self.connection_id);
            state.bound.insert(self.connection_id.clone(), occupant);
        }
        self.taken = true;
        Ok(())
    }

    /// Returns once something ended this opening; never for a place that nothing else ends.
    pub async fn terminated(&self) {
        match &self.opening {
            Some(opening) => opening.reached(OpeningPhase::Terminated).await,
            None => std::future::pending().await,
        }
    }
}

impl Drop for PendingOccupant {
    fn drop(&mut self) {
        if !self.taken {
            self.occupants.state().pending.remove(&self.connection_id);
        }
        if let Some(opening) = &self.opening {
            opening.phase.send_replace(OpeningPhase::Complete);
        }
    }
}
