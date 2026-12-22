//! Tasks whose life follows their owner, and work that must run when a future is dropped.
//!
//! Dropping a future is how work is cancelled here: it stops at its current `await` and only
//! destructors run. Two rules follow. Work that must not stop halfway (a touch that is down, a
//! half written file) runs in a task of its own that the caller waits on, never directly in the
//! caller's future. And cleanup that needs `await` is started from a destructor, as a new task.

use std::future::Future;
use std::pin::Pin;
use std::task::{Context, Poll};
use tokio::task::{AbortHandle, JoinError, JoinHandle};

/// A spawned task that is cancelled when its owner drops it.
#[derive(Debug)]
pub struct OwnedTask<T>(JoinHandle<T>);

impl<T: Send + 'static> OwnedTask<T> {
    pub fn spawn(future: impl Future<Output = T> + Send + 'static) -> Self {
        Self(tokio::spawn(future))
    }

    /// Stops the task at its next `await`.
    pub fn cancel(&self) {
        self.0.abort();
    }

    pub fn is_finished(&self) -> bool {
        self.0.is_finished()
    }

    pub fn abort_handle(&self) -> AbortHandle {
        self.0.abort_handle()
    }

    /// The task's value, or `None` when it was cancelled. A panic in the task continues here.
    pub async fn value(mut self) -> Option<T> {
        joined((&mut self.0).await)
    }
}

impl<T> Drop for OwnedTask<T> {
    fn drop(&mut self) {
        self.0.abort();
    }
}

impl<T> Future for OwnedTask<T> {
    type Output = Option<T>;

    fn poll(mut self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Self::Output> {
        Pin::new(&mut self.0).poll(context).map(joined)
    }
}

fn joined<T>(result: Result<T, JoinError>) -> Option<T> {
    match result {
        Ok(value) => Some(value),
        Err(error) if error.is_cancelled() => None,
        Err(error) => std::panic::resume_unwind(error.into_panic()),
    }
}

/// Runs `future` in a task of its own and waits for it: when the caller is dropped the work still
/// runs to its end, and nobody reads its result.
pub async fn run_to_completion<T: Send + 'static>(future: impl Future<Output = T> + Send + 'static) -> T {
    match tokio::spawn(future).await {
        Ok(value) => value,
        Err(error) if error.is_panic() => std::panic::resume_unwind(error.into_panic()),
        // Nothing holds the handle that could abort it, so this is the runtime shutting down.
        Err(_) => std::future::pending().await,
    }
}

/// Runs a closure when dropped, unless disarmed: what a cancellation handler does.
pub struct OnDrop<F: FnOnce()>(Option<F>);

impl<F: FnOnce()> OnDrop<F> {
    pub fn new(action: F) -> Self {
        Self(Some(action))
    }

    /// The work finished normally: the closure never runs.
    pub fn disarm(mut self) {
        self.0 = None;
    }
}

impl<F: FnOnce()> Drop for OnDrop<F> {
    fn drop(&mut self) {
        if let Some(action) = self.0.take() {
            action();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, Ordering};
    use tokio::sync::oneshot;

    #[tokio::test]
    async fn dropping_the_owner_cancels_the_task() {
        let stopped = Arc::new(AtomicBool::new(false));
        let flag = stopped.clone();
        let (started, running) = oneshot::channel();
        let task = OwnedTask::spawn(async move {
            let _guard = OnDrop::new(move || flag.store(true, Ordering::SeqCst));
            started.send(()).unwrap();
            std::future::pending::<()>().await;
        });
        running.await.unwrap();
        let abort = task.abort_handle();
        drop(task);
        while !abort.is_finished() {
            tokio::task::yield_now().await;
        }
        assert!(stopped.load(Ordering::SeqCst));
    }

    #[tokio::test]
    async fn work_that_runs_to_completion_outlives_its_caller() {
        let (release, released) = oneshot::channel::<()>();
        let (finished, done) = oneshot::channel();
        let caller = tokio::spawn(run_to_completion(async move {
            released.await.unwrap();
            finished.send(()).unwrap();
        }));
        tokio::task::yield_now().await;
        caller.abort();
        assert!(caller.await.unwrap_err().is_cancelled());
        release.send(()).unwrap();
        done.await.unwrap();
    }

    #[test]
    fn a_disarmed_guard_does_nothing() {
        let ran = AtomicBool::new(false);
        OnDrop::new(|| ran.store(true, Ordering::SeqCst)).disarm();
        assert!(!ran.load(Ordering::SeqCst));
        drop(OnDrop::new(|| ran.store(true, Ordering::SeqCst)));
        assert!(ran.load(Ordering::SeqCst));
    }
}
