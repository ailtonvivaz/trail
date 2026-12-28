//! A bounded handoff for process-only log sources. Reads and subscriptions cannot
//! take the process down or block the pipe that carries the app's output.
use std::{future::Future, time::SystemTime};
use tokio_util::sync::CancellationToken;
use trail_base::{Buffering, EventSender, OwnedTask, TrailResult, Yielded, event_stream};
use trail_diagnostics::{
    LogBackfillProviderPayload, LogBackfillRequest, LogEntry, LogFollowDrop, LogFollowDropReason,
    LogFollowProviderEvent as Event, LogFollowProviderSubscription, Subscription,
};

pub fn backfill(
    request: &LogBackfillRequest,
    entries: impl IntoIterator<Item = (SystemTime, LogEntry)>,
    coverage_start: Option<SystemTime>,
    missed: u64,
) -> LogBackfillProviderPayload {
    let start = SystemTime::now().checked_sub(std::time::Duration::from_secs(request.lookback_seconds as u64));
    let mut entries = entries
        .into_iter()
        .filter_map(|(time, entry)| start.is_none_or(|since| time >= since).then_some(entry))
        .collect::<Vec<_>>();
    let skip = entries.len().saturating_sub(request.limit as usize);
    entries.drain(..skip);
    let dropped = missed.saturating_add(skip as u64);
    LogBackfillProviderPayload {
        entries,
        truncated: dropped > 0,
        dropped_line_count: i64::try_from(dropped).unwrap_or(i64::MAX),
        diagnostics: Vec::new(),
        coverage_start,
    }
}

pub struct LiveLogs {
    sender: EventSender<TrailResult<Event>>,
    pending: u64,
}

impl LiveLogs {
    pub fn subscribe<F: Future<Output = TrailResult<()>> + Send + 'static>(
        producer: impl FnOnce(Self) -> F + Send + 'static,
    ) -> LogFollowProviderSubscription {
        let (sender, events) = event_stream(Buffering::Oldest(256));
        let stop = CancellationToken::new();
        let cancelled = stop.clone();
        let output = sender.clone();
        let task = OwnedTask::spawn(async move {
            tokio::select! {
                biased;
                _ = cancelled.cancelled() => {}
                result = producer(Self {sender:output.clone(), pending:0}) => {
                    if let Err(error) = result { output.send(Err(error)); }
                }
            }
            output.finish();
        });
        sender.on_termination(move |_| task.cancel());
        Subscription::new(events, move || {
            stop.cancel();
            async {}
        })
    }

    pub fn dropped(&mut self, count: u64) {
        self.pending = self.pending.saturating_add(count);
        if self.pending == 0 {
            return;
        }
        let count = i64::try_from(self.pending).unwrap_or(i64::MAX);
        let marker = LogFollowDrop::new(count, LogFollowDropReason::BufferOverflow).map(Event::Dropped);
        if let Yielded::Enqueued = self.sender.send(marker) {
            self.pending = 0;
        }
    }

    pub fn send(&mut self, entry: LogEntry) {
        self.dropped(0);
        if self.pending != 0 || matches!(self.sender.send(Ok(Event::Entry(entry))), Yielded::Dropped(_)) {
            self.pending = self.pending.saturating_add(1);
        }
    }
}
