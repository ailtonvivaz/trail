//! Serializes complete protocol exchanges and bounds admission before any byte is dispatched.

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use tokio::sync::{Mutex, OwnedMutexGuard, watch};
use trail_base::{OnDrop, TrailError, TrailErrorCode};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AndroidRunnerRequestGateError {
    QueueFull { maximum_queued_requests: usize },
    CancelledBeforeAdmission,
    Invalidated,
}

impl AndroidRunnerRequestGateError {
    pub fn trail_error(&self) -> TrailError {
        match self {
            Self::QueueFull { maximum_queued_requests } => {
                TrailError::new(TrailErrorCode::RunnerUnavailable, "The Android Runner request queue is full.")
                    .retryable(true)
                    .detail("maximumQueuedRequests", maximum_queued_requests.to_string())
            }
            Self::CancelledBeforeAdmission => TrailError::new(
                TrailErrorCode::Cancelled,
                "The Android Runner request was cancelled before dispatch.",
            ),
            Self::Invalidated => TrailError::new(
                TrailErrorCode::RunnerUnavailable,
                "The Android Runner generation was fenced before dispatch.",
            ),
        }
    }
}

pub(crate) struct AndroidRunnerRequestGate {
    maximum_queued_requests: usize,
    /// Fair: waiters are admitted in the order they asked.
    permit: Arc<Mutex<()>>,
    queued: AtomicUsize,
    invalidated: watch::Sender<bool>,
}

pub(crate) type AndroidRunnerPermit = OwnedMutexGuard<()>;

impl AndroidRunnerRequestGate {
    pub(crate) fn new(maximum_queued_requests: usize) -> Self {
        Self {
            maximum_queued_requests,
            permit: Arc::default(),
            queued: AtomicUsize::new(0),
            invalidated: watch::Sender::new(false),
        }
    }

    /// Dropping the future withdraws the request.
    pub(crate) async fn acquire(&self) -> Result<AndroidRunnerPermit, AndroidRunnerRequestGateError> {
        if *self.invalidated.borrow() {
            return Err(AndroidRunnerRequestGateError::Invalidated);
        }
        if let Ok(permit) = self.permit.clone().try_lock_owned() {
            return Ok(permit);
        }
        let admitted = self.queued.fetch_update(Ordering::SeqCst, Ordering::SeqCst, |queued| {
            (queued < self.maximum_queued_requests).then_some(queued + 1)
        });
        if admitted.is_err() {
            return Err(AndroidRunnerRequestGateError::QueueFull {
                maximum_queued_requests: self.maximum_queued_requests,
            });
        }
        let _leave = OnDrop::new(|| {
            self.queued.fetch_sub(1, Ordering::SeqCst);
        });
        let mut invalidated = self.invalidated.subscribe();
        tokio::select! {
            biased;
            // The sender lives in `self`, so this only resolves on invalidation.
            _ = invalidated.wait_for(|invalidated| *invalidated) => Err(AndroidRunnerRequestGateError::Invalidated),
            permit = self.permit.clone().lock_owned() => {
                if *self.invalidated.borrow() {
                    Err(AndroidRunnerRequestGateError::Invalidated)
                } else {
                    Ok(permit)
                }
            }
        }
    }

    /// Fences the gate while the uncertain mutation still owns its permit: every queued operation
    /// fails before dispatch.
    pub(crate) fn invalidate(&self) {
        self.invalidated.send_replace(true);
    }
}
