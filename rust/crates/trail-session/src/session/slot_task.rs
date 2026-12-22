//! Tasks a Session slot owns, and the deadline races its teardown runs.
//!
//! A slot task is stopped by asking it (`cancel`): its body checks the token at the points where it
//! may stop, and still reports how it ended, so the slot's state machine always hears the end.
//! Dropping it would skip that report.

use std::future::Future;

use tokio::sync::watch;
use tokio_util::sync::CancellationToken;
use trail_base::{RuntimeDeadlineOutcome, SharedClock, with_runtime_deadline};

/// A spawned task of a slot: cancelled by asking, awaited by anyone, any number of times.
#[derive(Debug, Clone)]
pub(crate) struct SlotTask {
    cancel: CancellationToken,
    finished: watch::Receiver<bool>,
}

impl SlotTask {
    pub(crate) fn spawn<F, Fut>(body: F) -> Self
    where
        F: FnOnce(CancellationToken) -> Fut,
        Fut: Future<Output = ()> + Send + 'static,
    {
        let cancel = CancellationToken::new();
        let (finished_sender, finished) = watch::channel(false);
        let work = body(cancel.clone());
        tokio::spawn(async move {
            work.await;
            // Nobody may wait any more; then there is nobody to tell.
            let _ = finished_sender.send(true);
        });
        Self { cancel, finished }
    }

    /// Asks the task to stop at its next cancellation point.
    pub(crate) fn cancel(&self) {
        self.cancel.cancel();
    }

    /// Returns once the task ended, however it ended.
    pub(crate) async fn value(&self) {
        let mut finished = self.finished.clone();
        // An error means the task is gone (it panicked or the runtime stops): it ended.
        let _ = finished.wait_for(|done| *done).await;
    }
}

/// `with_runtime_deadline`, from a slot task that may be asked to stop: once `cancel` is cancelled
/// the wait ends at once as a timeout, and the operation is cancelled as at its deadline.
pub(crate) async fn deadline_unless_cancelled<T, Fut>(
    deadline: u64,
    clock: &SharedClock,
    cancel: Option<&CancellationToken>,
    operation: Fut,
) -> RuntimeDeadlineOutcome<T>
where
    T: Send + 'static,
    Fut: Future<Output = T> + Send + 'static,
{
    let raced = with_runtime_deadline(deadline, clock.clone(), operation);
    match cancel {
        None => raced.await,
        Some(token) => tokio::select! {
            biased;
            () = token.cancelled() => RuntimeDeadlineOutcome::TimedOut,
            outcome = raced => outcome,
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, Ordering};
    use trail_base::testing::FakeRuntimeClock;

    #[tokio::test]
    async fn a_cancelled_task_still_reports_its_end() {
        let ended = Arc::new(AtomicBool::new(false));
        let flag = ended.clone();
        let task = SlotTask::spawn(|cancel| async move {
            cancel.cancelled().await;
            flag.store(true, Ordering::SeqCst);
        });
        task.cancel();
        task.value().await;
        task.value().await;
        assert!(ended.load(Ordering::SeqCst));
    }

    #[tokio::test]
    async fn cancelling_ends_the_wait_as_a_timeout() {
        let clock: SharedClock = Arc::new(FakeRuntimeClock::new(0));
        let token = CancellationToken::new();
        token.cancel();
        let outcome = deadline_unless_cancelled(10, &clock, Some(&token), async { 7 }).await;
        assert_eq!(outcome, RuntimeDeadlineOutcome::TimedOut);
        let outcome = deadline_unless_cancelled(10, &clock, None, async { 7 }).await;
        assert_eq!(outcome, RuntimeDeadlineOutcome::Completed(7));
    }
}
