//! The long-lived owners of devices, by the connection that holds each.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::{LogFollowController, SessionHoldController, SessionHoldReleaseReason};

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

#[derive(Default)]
struct State {
    /// Connections whose device is still being opened.
    pending: HashSet<String>,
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
        let mut state = self.state();
        if state.bound.contains_key(connection_id) || !state.pending.insert(connection_id.to_owned()) {
            return Err(
                TrailError::new(TrailErrorCode::InvalidArgument, taken_message).detail("connectionId", connection_id)
            );
        }
        Ok(PendingOccupant { occupants: self.clone(), connection_id: connection_id.to_owned(), taken: false })
    }

    /// Lets go of a connection's place once its owner closed.
    pub fn remove(&self, connection_id: &str) {
        let removed = self.state().bound.remove(connection_id);
        drop(removed);
    }

    /// The owners of `device_id` that a transition ends.
    pub fn of_device(&self, device_id: &DeviceId, keeps_session: bool) -> Vec<Arc<dyn DeviceOccupant>> {
        self.state()
            .bound
            .values()
            .filter(|occupant| occupant.device_id() == device_id && !(keeps_session && occupant.outlives_restart()))
            .cloned()
            .collect()
    }

    /// Admits nothing more and returns every owner there is.
    pub fn drain(&self) -> Vec<Arc<dyn DeviceOccupant>> {
        let mut state = self.state();
        state.draining = true;
        state.bound.values().cloned().collect()
    }

    pub fn count(&self) -> usize {
        self.state().bound.len()
    }
}

impl PendingOccupant {
    /// Gives the opened device to the connection. `None` when the daemon stopped admitting work
    /// meanwhile: the caller closes what it opened.
    #[must_use]
    pub fn bind(mut self, occupant: Arc<dyn DeviceOccupant>) -> Option<()> {
        self.taken = true;
        let mut state = self.occupants.state();
        state.pending.remove(&self.connection_id);
        if state.draining {
            return None;
        }
        state.bound.insert(self.connection_id.clone(), occupant);
        Some(())
    }
}

impl Drop for PendingOccupant {
    fn drop(&mut self) {
        if !self.taken {
            self.occupants.state().pending.remove(&self.connection_id);
        }
    }
}
