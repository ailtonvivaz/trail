use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{DeviceSessionConnection, GenerationToken};

/// Which generation each Simulator is reserved for: one at a time.
#[derive(Default)]
pub(crate) struct AdapterState(Mutex<Reservations>);

#[derive(Default)]
struct Reservations {
    by_device: HashMap<DeviceId, Reservation>,
    is_shutting_down: bool,
}

struct Reservation {
    token: GenerationToken,
    connection: Option<Arc<dyn DeviceSessionConnection>>,
}

impl AdapterState {
    fn locked(&self) -> MutexGuard<'_, Reservations> {
        // Every change is a single insert or removal, complete even if a holder panicked.
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) fn reserve(&self, token: &GenerationToken) -> TrailResult<()> {
        let mut state = self.locked();
        if state.is_shutting_down {
            return Err(TrailError::new(
                TrailErrorCode::RunnerUnavailable,
                "The iOS Simulator adapter is shutting down.",
            ));
        }
        if state.by_device.contains_key(&token.device_id) {
            return Err(TrailError::new(
                TrailErrorCode::RunnerUnavailable,
                "A Session generation is already reserved for this Simulator.",
            )
            .detail("deviceId", token.device_id.as_str()));
        }
        state.by_device.insert(token.device_id.clone(), Reservation { token: token.clone(), connection: None });
        Ok(())
    }

    /// False when the reservation is no longer this generation's.
    pub(crate) fn publish(&self, connection: Arc<dyn DeviceSessionConnection>, token: &GenerationToken) -> bool {
        let mut state = self.locked();
        let Some(reservation) = state.by_device.get_mut(&token.device_id).filter(|held| held.token == *token) else {
            return false;
        };
        reservation.connection = Some(connection);
        true
    }

    pub(crate) fn release(&self, token: &GenerationToken) {
        let mut state = self.locked();
        if state.by_device.get(&token.device_id).is_some_and(|held| held.token == *token) {
            state.by_device.remove(&token.device_id);
        }
    }

    pub(crate) fn clear(&self, device_id: &DeviceId) {
        self.locked().by_device.remove(device_id);
    }

    /// Refuses new reservations and answers the connections to shut down.
    pub(crate) fn begin_shutdown(&self) -> Vec<Arc<dyn DeviceSessionConnection>> {
        let mut state = self.locked();
        state.is_shutting_down = true;
        state.by_device.values().filter_map(|reservation| reservation.connection.clone()).collect()
    }

    pub(crate) fn finish_shutdown(&self) {
        self.locked().by_device.clear();
    }
}
