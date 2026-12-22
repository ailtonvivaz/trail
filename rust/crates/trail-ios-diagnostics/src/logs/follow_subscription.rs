//! Publishes events into a bounded stream, counting what the bound gave up and saying so as soon
//! as there is room again; and the subscription that owns the task feeding it.

use std::sync::Arc;

use tokio::sync::Mutex;
use tokio::task::JoinHandle;
use tokio_util::sync::CancellationToken;
use trail_base::{Buffering, EventSender, Termination, TrailError, TrailErrorCode, TrailResult, Yielded, event_stream};
use trail_diagnostics::{LogFollowDrop, LogFollowDropReason, Subscription};
use trail_logging::LogValue;

use super::LOG;

/// The two streams of a follow, which differ only in what they call a gap.
pub(super) struct EmitterKind<T> {
    /// The event that says `count` events were given up by the bound.
    pub(super) overflow: fn(i64) -> TrailResult<T>,
    /// The failure when that event itself cannot be delivered.
    pub(super) undeliverable: &'static str,
}

pub(super) fn provider_overflow(count: i64) -> TrailResult<trail_diagnostics::LogFollowProviderEvent> {
    LogFollowDrop::new(count, LogFollowDropReason::BufferOverflow)
        .map(trail_diagnostics::LogFollowProviderEvent::Dropped)
}

pub(super) struct Emitter<T> {
    sender: EventSender<TrailResult<T>>,
    kind: EmitterKind<T>,
    pending_overflow: i64,
    terminated: bool,
}

impl<T> Emitter<T> {
    pub(super) fn new(sender: EventSender<TrailResult<T>>, kind: EmitterKind<T>) -> Self {
        Self { sender, kind, pending_overflow: 0, terminated: false }
    }

    pub(super) fn emit(&mut self, event: T) {
        if self.terminated {
            return;
        }
        if self.pending_overflow > 0 {
            let marker = match (self.kind.overflow)(self.pending_overflow) {
                Ok(marker) => marker,
                Err(error) => return self.fail_marker(error),
            };
            match self.sender.send(Ok(marker)) {
                Yielded::Enqueued => self.pending_overflow = 0,
                Yielded::Dropped(_) => return,
                Yielded::Terminated(_) => {
                    self.terminated = true;
                    return;
                }
            }
        }
        match self.sender.send(Ok(event)) {
            Yielded::Enqueued => {}
            Yielded::Dropped(_) => self.pending_overflow = self.pending_overflow.saturating_add(1),
            Yielded::Terminated(_) => self.terminated = true,
        }
    }

    pub(super) fn finish(&mut self, mut error: Option<TrailError>) {
        if self.terminated {
            return;
        }
        if self.pending_overflow > 0 {
            let marker = match (self.kind.overflow)(self.pending_overflow) {
                Ok(marker) => marker,
                Err(error) => return self.fail_marker(error),
            };
            if matches!(self.sender.send(Ok(marker)), Yielded::Dropped(_)) {
                // What the bound gave up can no longer be counted: the stream says so instead of
                // ending as if nothing were missing.
                error = error.or_else(|| {
                    Some(
                        TrailError::new(TrailErrorCode::HostTransportUnavailable, self.kind.undeliverable)
                            .retryable(true),
                    )
                });
            }
        }
        self.terminated = true;
        match error {
            Some(error) => self.sender.fail(error),
            None => self.sender.finish(),
        }
    }

    fn fail_marker(&mut self, error: TrailError) {
        LOG.debug("Failed to construct a parsed log overflow event", &[("cause", LogValue::error(&error))]);
        self.terminated = true;
        self.sender.fail(error);
    }
}

struct FeedState {
    stop: CancellationToken,
    task: Mutex<Option<JoinHandle<()>>>,
}

impl FeedState {
    async fn close(&self) {
        self.stop.cancel();
        // Held while waiting, so a second close returns only once the task is gone too.
        let mut task = self.task.lock().await;
        if let Some(running) = task.take()
            && let Err(error) = running.await
        {
            LOG.debug("A log follow task failed", &[("cause", LogValue::error(&error))]);
        }
    }
}

/// A subscription over the task `feed` returns. The task ends when its token is cancelled, which a
/// close or a reader that goes away does; a close returns once the task has ended.
pub(super) fn subscription<T, F>(
    capacity: usize,
    kind: EmitterKind<T>,
    feed: impl FnOnce(Emitter<T>, CancellationToken) -> F,
) -> Subscription<T>
where
    T: Send + 'static,
    F: Future<Output = ()> + Send + 'static,
{
    let (sender, events) = event_stream(Buffering::Oldest(capacity));
    let stop = CancellationToken::new();
    let cancelled = stop.clone();
    sender.on_termination(move |termination| {
        if termination == Termination::Cancelled {
            cancelled.cancel();
        }
    });
    let task = tokio::spawn(feed(Emitter::new(sender, kind), stop.clone()));
    let state = Arc::new(FeedState { stop, task: Mutex::new(Some(task)) });
    Subscription::new(events, move || {
        let state = state.clone();
        async move { state.close().await }
    })
}
