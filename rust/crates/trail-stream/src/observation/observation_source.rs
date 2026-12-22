//! How observed values reach the observation channel.

use std::future::Future;
use std::sync::Arc;
use std::time::Duration;

use futures_util::future::{BoxFuture, FutureExt};
use futures_util::stream::{self, BoxStream, StreamExt};
use serde::{Deserialize, Serialize};
use trail_base::{ContinuousRuntimeClock, OnDrop, SharedClock, TrailResult};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Runtime, "observation");

/// How a topic of the observation channel behaves: `state` carries the current value (a new
/// subscriber gets it at once, a slow one only ever sees the newest), `flow` carries events in
/// order with a numbered position (a slow subscriber is told how many it lost).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ObservationTopicClass {
    State,
    Flow,
}

impl ObservationTopicClass {
    pub const ALL: [Self; 2] = [Self::State, Self::Flow];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::State => "state",
            Self::Flow => "flow",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

type Read<V> = Arc<dyn Fn() -> BoxFuture<'static, TrailResult<V>> + Send + Sync>;

/// The only place a state poll is allowed: one loop per shared observation, alive only while
/// consumed.
///
/// The stream is pulled, not pushed: nothing reads or sleeps until the consumer asks for the next
/// element, so a stream nobody iterates costs nothing and a dropped consumer stops the loop.
pub struct PollingObservationSource<V> {
    interval: Duration,
    read: Read<V>,
    clock: SharedClock,
}

struct Progress<V> {
    last: Option<V>,
    failed: bool,
}

impl<V: Clone + PartialEq + Send + 'static> PollingObservationSource<V> {
    pub fn new<F, Fut>(interval: Duration, read: F) -> Self
    where
        F: Fn() -> Fut + Send + Sync + 'static,
        Fut: Future<Output = TrailResult<V>> + Send + 'static,
    {
        Self {
            interval,
            read: Arc::new(move || read().boxed()),
            clock: ContinuousRuntimeClock::shared(),
        }
    }

    pub fn with_clock(mut self, clock: SharedClock) -> Self {
        self.clock = clock;
        self
    }

    /// First element is the current value; later elements only when the value changed. A failed
    /// read is the last element. The loop ends when the stream is dropped.
    pub fn values(&self) -> BoxStream<'static, TrailResult<V>> {
        let interval = self.interval;
        let read = self.read.clone();
        let clock = self.clock.clone();
        let progress = Progress {
            last: None,
            failed: false,
        };
        stream::unfold(progress, move |mut progress| {
            let read = read.clone();
            let clock = clock.clone();
            async move {
                if progress.failed {
                    return None;
                }
                loop {
                    if progress.last.is_some() {
                        let cancelled = OnDrop::new(|| {
                            LOG.debug(
                                "Polling observation stopped: its consumer was cancelled",
                                &[],
                            );
                        });
                        clock.sleep_for(interval).await;
                        cancelled.disarm();
                    } else {
                        LOG.debug(
                            "Polling observation started",
                            &[("every", LogValue::public(interval))],
                        );
                    }
                    match read().await {
                        Ok(value) => {
                            if progress.last.as_ref() != Some(&value) {
                                progress.last = Some(value.clone());
                                return Some((Ok(value), progress));
                            }
                        }
                        Err(error) => {
                            progress.failed = true;
                            return Some((Err(error), progress));
                        }
                    }
                }
            }
        })
        .boxed()
    }
}
