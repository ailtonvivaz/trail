use crate::clock::{RuntimeClock, SharedClock};
use crate::task::OwnedTask;
use std::future::Future;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RuntimeDeadlineOutcome<T> {
    Completed(T),
    TimedOut,
}

/// The instant `nanoseconds` from now on `clock`, saturating.
pub fn runtime_deadline(nanoseconds: u64, clock: &dyn RuntimeClock) -> u64 {
    clock.now().saturating_add(nanoseconds)
}

/// Runs `operation` until `deadline`. Its task is separate, so an operation that blocks without
/// yielding cannot hold the caller (a shutdown) past the deadline; a result that arrives after the
/// deadline counts as late.
pub async fn with_runtime_deadline<T: Send + 'static>(
    deadline: u64,
    clock: SharedClock,
    operation: impl Future<Output = T> + Send + 'static,
) -> RuntimeDeadlineOutcome<T> {
    if deadline <= clock.now() {
        return RuntimeDeadlineOutcome::TimedOut;
    }
    let task = OwnedTask::spawn(operation);
    tokio::select! {
        biased;
        value = task => match value {
            Some(value) if clock.now() < deadline => RuntimeDeadlineOutcome::Completed(value),
            _ => RuntimeDeadlineOutcome::TimedOut,
        },
        () = clock.sleep_until(deadline) => RuntimeDeadlineOutcome::TimedOut,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::FakeRuntimeClock;
    use std::sync::Arc;

    #[tokio::test]
    async fn completes_before_the_deadline_and_times_out_after_it() {
        let clock = Arc::new(FakeRuntimeClock::new(100));
        assert_eq!(
            with_runtime_deadline(200, clock.clone(), async { 7 }).await,
            RuntimeDeadlineOutcome::Completed(7)
        );
        assert_eq!(
            with_runtime_deadline(100, clock.clone(), async { 7 }).await,
            RuntimeDeadlineOutcome::TimedOut
        );
        let waiting = tokio::spawn(with_runtime_deadline(200, clock.clone(), std::future::pending::<()>()));
        clock.advance_to_sleep_until(200).await;
        assert_eq!(waiting.await.unwrap(), RuntimeDeadlineOutcome::TimedOut);
    }

    #[tokio::test]
    async fn a_result_past_the_deadline_is_late() {
        let clock = Arc::new(FakeRuntimeClock::new(0));
        let moved = clock.clone();
        let outcome = with_runtime_deadline(10, clock, async move {
            moved.advance_to(10);
            7
        })
        .await;
        assert_eq!(outcome, RuntimeDeadlineOutcome::TimedOut);
    }
}
