//! A daemon's own change signal beside the platform's.

use std::future::Future;
use std::time::Duration;

use trail_base::{Buffering, DeviceId, EventStream, OwnedTask, TrailResult, event_stream};
use trail_logging::{Area, LogValue, Logger};

pub(crate) static LOG: Logger = Logger::new(Area::Daemon, "observation-signals");

/// How long a platform signal that could not open waits before it is asked for again.
pub(crate) const FAILURE_RETRY: Duration = Duration::from_secs(15);

/// `own` plus a platform signal opened by `open`, and opened again when it ends or fails (beside
/// `own`, which is never lost). A failure is logged and retried after `failure_retry`; a reopened
/// source yields once, to read what changed while it was gone.
pub(crate) fn merged_with_platform_signal<F, Fut>(
    mut own: EventStream<()>,
    device_id: &DeviceId,
    label: &'static str,
    failure_retry: Duration,
    open: F,
) -> EventStream<()>
where
    F: Fn() -> Fut + Send + 'static,
    Fut: Future<Output = TrailResult<EventStream<()>>> + Send,
{
    let (sender, merged) = event_stream(Buffering::Newest(1));
    let forwarded = sender.clone();
    let forward_own = OwnedTask::spawn(async move {
        while own.next().await.is_some() {
            forwarded.send(());
        }
        forwarded.finish();
    });
    let (forwarded, device_id) = (sender.clone(), device_id.clone());
    let forward_platform = OwnedTask::spawn(async move {
        let mut reopened = false;
        loop {
            let mut retry = Duration::from_secs(1);
            match open().await {
                Ok(mut platform) => {
                    // One read catches what changed while the source was gone.
                    if reopened {
                        forwarded.send(());
                    }
                    while platform.next().await.is_some() {
                        forwarded.send(());
                    }
                }
                Err(error) => {
                    // No platform signal now (device busy, Runner down or older, none on this
                    // platform).
                    LOG.debug(
                        "Platform change signal unavailable",
                        &[
                            ("source", LogValue::public(label)),
                            ("deviceId", LogValue::id(&device_id)),
                            ("error.type", LogValue::error_type(&error)),
                        ],
                    );
                    retry = failure_retry;
                }
            }
            reopened = true;
            tokio::time::sleep(retry).await;
        }
    });
    sender.on_termination(move |_| drop((forward_own, forward_platform)));
    merged
}

#[cfg(test)]
mod tests {
    use std::sync::{Arc, Mutex};

    use tokio::time::Instant;
    use trail_base::{EventSender, TrailError, TrailErrorCode};

    use super::*;

    /// A platform source that opens the way the test lists, one entry per attempt.
    #[derive(Clone, Default)]
    struct Platform {
        opened: Arc<Mutex<Vec<Duration>>>,
        sources: Arc<Mutex<Vec<Option<EventStream<()>>>>>,
    }

    impl Platform {
        /// `None` refuses; a source opens.
        fn new(mut sources: Vec<Option<EventStream<()>>>) -> Self {
            sources.reverse();
            Self { opened: Arc::default(), sources: Arc::new(Mutex::new(sources)) }
        }

        fn beside(&self, own: EventStream<()>, started: Instant) -> EventStream<()> {
            let platform = self.clone();
            let device_id = DeviceId::parse("android-emulator:signals").unwrap();
            merged_with_platform_signal(own, &device_id, "Test", FAILURE_RETRY, move || {
                let platform = platform.clone();
                async move {
                    platform.opened.lock().unwrap().push(started.elapsed());
                    let source = platform.sources.lock().unwrap().pop().flatten();
                    source.ok_or_else(|| TrailError::new(TrailErrorCode::CapabilityUnavailable, "No signal."))
                }
            })
        }

        fn opened(&self) -> Vec<Duration> {
            self.opened.lock().unwrap().clone()
        }
    }

    fn source() -> (EventSender<()>, EventStream<()>) {
        event_stream(Buffering::Newest(1))
    }

    #[tokio::test(start_paused = true)]
    async fn a_platform_that_refuses_is_asked_again_and_the_read_it_missed_is_made() {
        let (own, own_changes) = source();
        let (platform, platform_changes) = source();
        let opened = Platform::new(vec![None, Some(platform_changes)]);
        let mut merged = opened.beside(own_changes, Instant::now());

        // The daemon's own change arrives while the platform has no signal.
        own.send(());
        assert_eq!(merged.next().await, Some(()));
        // The second opening says so once, for what changed in between.
        assert_eq!(merged.next().await, Some(()));
        assert_eq!(opened.opened(), [Duration::ZERO, FAILURE_RETRY]);
        platform.send(());
        assert_eq!(merged.next().await, Some(()));
    }

    #[tokio::test(start_paused = true)]
    async fn a_platform_source_that_ends_opens_again_after_a_second() {
        let (_own, own_changes) = source();
        let (first, first_changes) = source();
        let (_second, second_changes) = source();
        let opened = Platform::new(vec![Some(first_changes), Some(second_changes)]);
        let mut merged = opened.beside(own_changes, Instant::now());

        first.finish();
        assert_eq!(merged.next().await, Some(()));
        assert_eq!(opened.opened(), [Duration::ZERO, Duration::from_secs(1)]);
    }

    #[tokio::test(start_paused = true)]
    async fn the_merge_ends_with_the_daemons_own_signal() {
        let (own, own_changes) = source();
        let (_platform, platform_changes) = source();
        let mut merged = Platform::new(vec![Some(platform_changes)]).beside(own_changes, Instant::now());
        own.finish();
        assert_eq!(merged.next().await, None);
    }
}
