//! Tasks a Session slot owns, and the deadline its teardown waits under.
//!
//! A slot task is stopped by asking it (`cancel`): its body checks the token at the points where it
//! may stop, and still reports how it ended, so the slot's state machine always hears the end.
//! Dropping it would skip that report.

use std::future::Future;

use tokio::sync::{oneshot, watch};
use tokio_util::sync::CancellationToken;
use trail_base::{RuntimeDeadlineOutcome, SharedClock};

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

/// Runs `operation` in a task of its own and waits for it until `deadline`. The wait ends with the
/// operation's value, with `TimedOut` at the deadline (an operation that finishes at or after it
/// counts as timed out too), or at once with `TimedOut` when `cancel` is cancelled (the waiter is
/// gone). The operation is never cut: a teardown keeps running after its wait ended, so a provider
/// that does not finish only stops being waited for. Nothing starts once the deadline has passed.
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
    if deadline <= clock.now() {
        return RuntimeDeadlineOutcome::TimedOut;
    }
    let (sender, receiver) = oneshot::channel();
    let operation_clock = clock.clone();
    tokio::spawn(async move {
        let value = operation.await;
        let outcome = if operation_clock.now() < deadline {
            RuntimeDeadlineOutcome::Completed(value)
        } else {
            RuntimeDeadlineOutcome::TimedOut
        };
        // The waiter may have stopped waiting; then the late outcome goes nowhere.
        let _ = sender.send(outcome);
    });
    let waiter_gone = async {
        match cancel {
            Some(cancel) => cancel.cancelled().await,
            None => std::future::pending().await,
        }
    };
    tokio::select! {
        biased;
        outcome = receiver => outcome.unwrap_or(RuntimeDeadlineOutcome::TimedOut),
        () = waiter_gone => RuntimeDeadlineOutcome::TimedOut,
        () = clock.sleep_until(deadline) => RuntimeDeadlineOutcome::TimedOut,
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

    #[tokio::test]
    async fn the_operation_runs_to_its_end_after_its_wait_ended() {
        let clock: SharedClock = Arc::new(FakeRuntimeClock::new(0));
        let token = CancellationToken::new();
        token.cancel();
        let (finished, ran) = oneshot::channel();
        let outcome = deadline_unless_cancelled(10, &clock, Some(&token), async move {
            let _ = finished.send(());
        })
        .await;
        assert_eq!(outcome, RuntimeDeadlineOutcome::TimedOut);
        ran.await.expect("the operation ran to its end");
    }

    #[tokio::test]
    async fn nothing_starts_once_the_deadline_passed() {
        let clock: SharedClock = Arc::new(FakeRuntimeClock::new(20));
        let started = Arc::new(AtomicBool::new(false));
        let flag = started.clone();
        let outcome =
            deadline_unless_cancelled(10, &clock, None, async move { flag.store(true, Ordering::SeqCst) }).await;
        assert_eq!(outcome, RuntimeDeadlineOutcome::TimedOut);
        tokio::task::yield_now().await;
        assert!(!started.load(Ordering::SeqCst));
    }
}
