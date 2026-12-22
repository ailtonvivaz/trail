//! The host's own signals that the device list may have changed.

use std::fmt;
use std::sync::Arc;

use trail_base::{Buffering, EventStream, OwnedTask, event_stream};

type Open = Arc<dyn Fn() -> EventStream<()> + Send + Sync>;

/// The host's own signals that the device catalog may have changed: a write to the CoreSimulator
/// device set, a line from adb's `host:track-devices-l`. Each `open()` starts its own watch; the
/// stream ends (and the watch stops) when its consumer drops it.
#[derive(Clone)]
pub struct DaemonDeviceCatalogChanges {
    open: Open,
}

impl fmt::Debug for DaemonDeviceCatalogChanges {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DaemonDeviceCatalogChanges").finish_non_exhaustive()
    }
}

impl DaemonDeviceCatalogChanges {
    pub fn new(open: impl Fn() -> EventStream<()> + Send + Sync + 'static) -> Self {
        Self { open: Arc::new(open) }
    }

    /// No host signal: only Session phases and the safety interval re-read the catalog.
    pub fn no_host_signals() -> Self {
        Self::new(|| {
            let (sender, stream) = event_stream(Buffering::Newest(1));
            sender.finish();
            stream
        })
    }

    /// Every source's signals in one stream, latest-only; it ends when all sources have ended.
    pub fn merging(sources: Vec<Self>) -> Self {
        Self::new(move || {
            let (sender, merged) = event_stream(Buffering::Newest(1));
            let streams: Vec<EventStream<()>> = sources.iter().map(Self::open).collect();
            let relayed = sender.clone();
            let relay = OwnedTask::spawn(async move {
                let relays: Vec<OwnedTask<()>> = streams
                    .into_iter()
                    .map(|mut stream| {
                        let sender = relayed.clone();
                        OwnedTask::spawn(async move {
                            while stream.next().await.is_some() {
                                sender.send(());
                            }
                        })
                    })
                    .collect();
                for relay in relays {
                    relay.value().await;
                }
                relayed.finish();
            });
            sender.on_termination(move |_| drop(relay));
            merged
        })
    }

    pub fn open(&self) -> EventStream<()> {
        (self.open)()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use trail_base::ChangeSignal;

    #[tokio::test]
    async fn a_merged_watch_hears_every_source_and_ends_with_the_last() {
        let (first, second) = (ChangeSignal::<()>::new(), ChangeSignal::<()>::new());
        let (one, two) = (first.clone(), second.clone());
        let merged = DaemonDeviceCatalogChanges::merging(vec![
            DaemonDeviceCatalogChanges::new(move || one.changes(None)),
            DaemonDeviceCatalogChanges::new(move || two.changes(None)),
        ]);
        let mut changes = merged.open();
        first.notify_all();
        assert_eq!(changes.next().await, Some(()));
        second.notify_all();
        assert_eq!(changes.next().await, Some(()));

        let mut silent = DaemonDeviceCatalogChanges::merging(vec![
            DaemonDeviceCatalogChanges::no_host_signals(),
            DaemonDeviceCatalogChanges::no_host_signals(),
        ])
        .open();
        assert_eq!(silent.next().await, None);
    }

    #[tokio::test]
    async fn dropping_a_merged_watch_stops_its_sources() {
        let signal = ChangeSignal::<()>::new();
        let source = signal.clone();
        let changes =
            DaemonDeviceCatalogChanges::merging(vec![DaemonDeviceCatalogChanges::new(move || source.changes(None))])
                .open();
        assert_eq!(signal.observer_count(), 1);
        drop(changes);
        while signal.observer_count() > 0 {
            tokio::task::yield_now().await;
        }
    }
}
