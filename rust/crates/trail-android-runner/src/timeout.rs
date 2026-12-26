//! Deadlines on the injected clock.

use std::future::Future;
use std::time::Duration;

use trail_base::{RuntimeClock, TrailError, TrailErrorCode, monotonic_deadline};

pub(crate) fn deadline_error(operation: &str) -> TrailError {
    TrailError::new(TrailErrorCode::Timeout, "The Android Runner operation exceeded its deadline.")
        .retryable(true)
        .detail("operation", operation)
}

/// The monotonic instant `duration` from now on `clock`, saturating instead of overflowing.
pub fn android_runner_deadline(duration: Duration, clock: &dyn RuntimeClock) -> u64 {
    monotonic_deadline(duration, clock.now())
}

/// Runs `body`, dropping it at the deadline.
pub async fn with_android_runner_timeout<T, E: From<TrailError>>(
    duration: Duration,
    operation: &str,
    clock: &dyn RuntimeClock,
    body: impl Future<Output = Result<T, E>>,
) -> Result<T, E> {
    let deadline = android_runner_deadline(duration, clock);
    tokio::select! {
        biased;
        value = body => value,
        () = clock.sleep_until(deadline) => Err(deadline_error(operation).into()),
    }
}
