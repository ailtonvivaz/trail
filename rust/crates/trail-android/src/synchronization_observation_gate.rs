//! Serial admission lane for the Android observations the Runtime's synchronization consumes.
//!
//! The Runtime stays the only owner of freshness, polling, change and settle semantics. This gate
//! only enforces the platform boundary the runtime contract asks for: a generation performs at
//! most one observation capture at a time, queued captures are bounded and teardown can fence
//! every capture that has not started yet. It serves both the Runner's perception captures and the
//! visual observation source of the screen stream.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use tokio::sync::oneshot;
use trail_base::{OnDrop, TrailError, TrailErrorCode, TrailResult, run_to_completion};
use trail_runtime::{PlatformVisualObservationSubscription, PlatformVisualSample};

const DEFAULT_MAXIMUM_QUEUED_OBSERVATIONS: usize = 32;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Snapshot {
    pub observation_in_flight: bool,
    pub queued_observation_count: usize,
    pub is_invalidated: bool,
}

struct Waiter {
    id: u64,
    admit: oneshot::Sender<TrailResult<Permit>>,
}

#[derive(Default)]
struct State {
    observation_in_flight: bool,
    terminal_error: Option<TrailError>,
    next_waiter_id: u64,
    waiters: VecDeque<Waiter>,
}

struct Shared {
    maximum_queued_observations: usize,
    state: Mutex<State>,
}

impl Shared {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Hands the permit to the next waiter still there, or frees it.
    fn release(self: &Arc<Self>) {
        loop {
            let waiter = {
                let mut state = self.state();
                if state.terminal_error.is_some() {
                    state.observation_in_flight = false;
                    return;
                }
                let Some(waiter) = state.waiters.pop_front() else {
                    state.observation_in_flight = false;
                    return;
                };
                waiter
            };
            match waiter.admit.send(Ok(Permit(Some(Arc::clone(self))))) {
                Ok(()) => return,
                // The waiter left; its permit must not release a second time.
                Err(Ok(mut permit)) => permit.0 = None,
                Err(Err(_)) => {}
            }
        }
    }
}

/// The single observation permit; dropping it admits the next capture.
struct Permit(Option<Arc<Shared>>);

impl Drop for Permit {
    fn drop(&mut self) {
        if let Some(shared) = self.0.take() {
            shared.release();
        }
    }
}

#[derive(Clone)]
pub struct AndroidSynchronizationObservationGate(Arc<Shared>);

impl Default for AndroidSynchronizationObservationGate {
    fn default() -> Self {
        Self::with_capacity(DEFAULT_MAXIMUM_QUEUED_OBSERVATIONS)
    }
}

impl AndroidSynchronizationObservationGate {
    pub fn new() -> Self {
        Self::default()
    }

    /// `maximum_queued_observations` of zero is taken as one.
    pub fn with_capacity(maximum_queued_observations: usize) -> Self {
        Self(Arc::new(Shared {
            maximum_queued_observations: maximum_queued_observations.max(1),
            state: Mutex::default(),
        }))
    }

    /// Runs one observation while holding the generation's single observation permit.
    ///
    /// Dropping the future while queued removes the waiter. Dropping it after admission does not
    /// release the permit early: the operation must actually return before another capture can
    /// start, so it runs to its end in a task of its own.
    pub async fn with_observation<T: Send + 'static>(
        &self,
        operation: impl Future<Output = TrailResult<T>> + Send + 'static,
    ) -> TrailResult<T> {
        let permit = self.acquire().await?;
        run_to_completion(async move {
            let _permit = permit;
            operation.await
        })
        .await
    }

    /// Fences teardown. The active capture keeps its permit until it returns; all queued and new
    /// captures fail at once and can never reach the Runner or the visual source.
    pub fn close(&self) {
        self.invalidate(
            TrailError::new(TrailErrorCode::Cancelled, "Android synchronization observations are closed.")
                .detail("reason", "android_synchronization_closed"),
        );
    }

    /// Fences the generation with the error its owner selected. The first terminal error wins so a
    /// later teardown cannot disguise the failure that retired the generation.
    pub fn invalidate(&self, error: TrailError) {
        let pending = {
            let mut state = self.0.state();
            if state.terminal_error.is_some() {
                return;
            }
            state.terminal_error = Some(error.clone());
            std::mem::take(&mut state.waiters)
        };
        for waiter in pending {
            // A waiter that already left has nothing to learn.
            drop(waiter.admit.send(Err(error.clone())));
        }
    }

    /// Lightweight state for Session diagnostics and tests; no device or app content.
    pub fn snapshot(&self) -> Snapshot {
        let state = self.0.state();
        Snapshot {
            observation_in_flight: state.observation_in_flight,
            queued_observation_count: state.waiters.len(),
            is_invalidated: state.terminal_error.is_some(),
        }
    }

    async fn acquire(&self) -> TrailResult<Permit> {
        let (id, admitted) = {
            let mut state = self.0.state();
            if let Some(error) = &state.terminal_error {
                return Err(error.clone());
            }
            if !state.observation_in_flight {
                state.observation_in_flight = true;
                return Ok(Permit(Some(Arc::clone(&self.0))));
            }
            if state.waiters.len() >= self.0.maximum_queued_observations {
                return Err(TrailError::new(
                    TrailErrorCode::RunnerUnavailable,
                    "The Android synchronization observation queue is full.",
                )
                .retryable(true)
                .detail("reason", "android_synchronization_queue_full")
                .detail("maximumQueuedObservations", self.0.maximum_queued_observations.to_string()));
            }
            let Some(id) = state.next_waiter_id.checked_add(1) else {
                return Err(TrailError::new(
                    TrailErrorCode::Internal,
                    "The Android synchronization observation sequence is exhausted.",
                ));
            };
            state.next_waiter_id = id;
            let (admit, admitted) = oneshot::channel();
            state.waiters.push_back(Waiter { id, admit });
            (id, admitted)
        };
        let shared = Arc::clone(&self.0);
        let leaving = OnDrop::new(move || shared.state().waiters.retain(|waiter| waiter.id != id));
        let admitted = admitted.await;
        leaving.disarm();
        admitted.unwrap_or_else(|_| {
            Err(TrailError::new(TrailErrorCode::Cancelled, "Android synchronization observations are closed.")
                .detail("reason", "android_synchronization_closed"))
        })
    }
}

/// A visual observation whose samples are taken inside the Session's synchronization gate, so a
/// visual read and a Perception read of the same Session never interleave.
pub struct AndroidSynchronizationVisualSubscription {
    upstream: Arc<dyn PlatformVisualObservationSubscription>,
    gate: AndroidSynchronizationObservationGate,
}

impl AndroidSynchronizationVisualSubscription {
    pub fn new(
        upstream: Arc<dyn PlatformVisualObservationSubscription>,
        gate: AndroidSynchronizationObservationGate,
    ) -> Self {
        Self { upstream, gate }
    }
}

#[async_trait]
impl PlatformVisualObservationSubscription for AndroidSynchronizationVisualSubscription {
    async fn latest(&self) -> Result<PlatformVisualSample, TrailError> {
        let upstream = Arc::clone(&self.upstream);
        self.gate.with_observation(async move { upstream.latest().await }).await
    }

    fn cancel(&self) {
        self.upstream.cancel();
    }
}
