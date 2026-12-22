//! Owns exactly one Runner generation per Android device and serializes adapter shutdown.

use std::collections::HashMap;
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;
use trail_runtime::{DeviceSessionConnection, GenerationToken, SessionTeardownReport};

use crate::connection::LOG;

type TeardownFuture = Pin<Box<dyn Future<Output = SessionTeardownReport> + Send>>;

pub type AndroidRunnerTeardown = Arc<dyn Fn() -> TeardownFuture + Send + Sync>;

/// Re-proves absence after an inconclusive teardown; the argument is another adb route of the
/// same-boot device to run the guest commands over when the generation's own serial is gone.
pub type AndroidRunnerRecovery = Arc<dyn Fn(Option<String>) -> TeardownFuture + Send + Sync>;

struct Reservation {
    token: GenerationToken,
    connection: Option<Arc<dyn DeviceSessionConnection>>,
    teardown: Option<AndroidRunnerTeardown>,
    recovery: Option<AndroidRunnerRecovery>,
    /// The generation was torn down and could not prove its Runner gone: it no longer serves a
    /// Session.
    teardown_unproven: bool,
}

#[derive(Default)]
struct State {
    reservations: HashMap<DeviceId, Reservation>,
    is_shutting_down: bool,
}

impl State {
    fn reservation_of(&mut self, token: &GenerationToken) -> Option<&mut Reservation> {
        self.reservations.get_mut(&token.device_id).filter(|reservation| reservation.token == *token)
    }
}

pub struct AndroidRunnerGenerationState {
    /// How messages name the adapter's devices ("Android Emulator", "Android device").
    device_kind: String,
    state: Mutex<State>,
}

impl AndroidRunnerGenerationState {
    pub fn new(device_kind: impl Into<String>) -> Self {
        Self { device_kind: device_kind.into(), state: Mutex::default() }
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn reserve(&self, token: &GenerationToken) -> TrailResult<()> {
        let mut state = self.state();
        if state.is_shutting_down {
            return Err(TrailError::new(
                TrailErrorCode::RunnerUnavailable,
                format!("The {} adapter is shutting down.", self.device_kind),
            ));
        }
        if state.reservations.contains_key(&token.device_id) {
            return Err(TrailError::new(
                TrailErrorCode::RunnerUnavailable,
                format!("A Runner generation is already reserved for this {}.", self.device_kind),
            )
            .detail("deviceId", token.device_id.as_str()));
        }
        state.reservations.insert(
            token.device_id.clone(),
            Reservation {
                token: token.clone(),
                connection: None,
                teardown: None,
                recovery: None,
                teardown_unproven: false,
            },
        );
        Ok(())
    }

    /// Reserves the device's Runner generation for `token`, first recovering what an earlier
    /// generation left reserved. A generation whose teardown could not prove its Runner gone keeps
    /// its reservation; once the Runtime has closed its Session (the device changed owner or state
    /// while it was quarantined), nothing would ever recover it, and every later Session would be
    /// refused until the daemon restarts. The leftover's own recovery runs here, over
    /// `guest_serial` (the device's current adb route), and the reservation is replaced only when
    /// that proves the old Runner absent. A generation that was never torn down still serves its
    /// Session and keeps refusing. The Runtime opens a new Session on a device only once the slot
    /// that held the old generation is gone (a quarantined Session admits no new one), so no later
    /// recovery for the replaced generation can reach the new reservation.
    pub async fn reserve_recovering(&self, token: &GenerationToken, guest_serial: Option<String>) -> TrailResult<()> {
        let leftover = self
            .state()
            .reservations
            .get(&token.device_id)
            .filter(|existing| existing.token != *token && existing.teardown_unproven)
            .map(|existing| existing.token.clone());
        if let Some(leftover) = leftover
            && let Some(recovery) = self.recovery_action(&token.device_id)
        {
            let report = recovery(guest_serial).await;
            LOG.debug(
                "android_runner_leftover_reservation_recovered",
                &[
                    ("absenceProven", LogValue::public(report.resource_absence_proven)),
                    ("failures", LogValue::public(report.failures.len())),
                ],
            );
            if report.resource_absence_proven {
                self.release(&leftover);
            }
        }
        self.reserve(token)
    }

    /// Records that `token`'s teardown ran and could not prove its Runner gone.
    pub fn mark_teardown_unproven(&self, token: &GenerationToken) {
        if let Some(reservation) = self.state().reservation_of(token) {
            reservation.teardown_unproven = true;
        }
    }

    pub fn attach_teardown(
        &self,
        teardown: AndroidRunnerTeardown,
        recovery: AndroidRunnerRecovery,
        token: &GenerationToken,
    ) -> bool {
        let mut state = self.state();
        let Some(reservation) = state.reservation_of(token) else { return false };
        reservation.teardown = Some(teardown);
        reservation.recovery = Some(recovery);
        true
    }

    pub fn publish(&self, connection: Arc<dyn DeviceSessionConnection>, token: &GenerationToken) -> bool {
        let mut state = self.state();
        let Some(reservation) = state.reservation_of(token) else { return false };
        reservation.connection = Some(connection);
        true
    }

    pub fn release(&self, token: &GenerationToken) {
        let removed = {
            let mut state = self.state();
            if state.reservation_of(token).is_some() {
                state.reservations.remove(&token.device_id)
            } else {
                None
            }
        };
        // Outside the lock: a reservation holds the generation's connection.
        drop(removed);
    }

    pub fn clear(&self, device_id: &DeviceId) {
        let removed = self.state().reservations.remove(device_id);
        drop(removed);
    }

    pub fn recovery_action(&self, device_id: &DeviceId) -> Option<AndroidRunnerRecovery> {
        let state = self.state();
        let reservation = state.reservations.get(device_id)?;
        if let Some(recovery) = &reservation.recovery {
            return Some(recovery.clone());
        }
        let teardown = reservation.teardown.clone()?;
        Some(Arc::new(move |_| teardown()))
    }

    /// The reserved generation's token (its boot identity says which boot a recovery may ride).
    pub fn token(&self, device_id: &DeviceId) -> Option<GenerationToken> {
        self.state().reservations.get(device_id).map(|reservation| reservation.token.clone())
    }

    pub fn begin_shutdown(&self) -> Vec<AndroidRunnerTeardown> {
        let mut state = self.state();
        state.is_shutting_down = true;
        state
            .reservations
            .values()
            .filter_map(|reservation| match &reservation.connection {
                Some(connection) => {
                    let connection = connection.clone();
                    let teardown: AndroidRunnerTeardown = Arc::new(move || {
                        let connection = connection.clone();
                        Box::pin(async move { connection.shutdown().await })
                    });
                    Some(teardown)
                }
                None => reservation.teardown.clone(),
            })
            .collect()
    }

    pub fn finish_shutdown(&self) {
        let removed = std::mem::take(&mut self.state().reservations);
        drop(removed);
    }
}
