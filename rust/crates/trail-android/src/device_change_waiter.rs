//! Lets a start or restart sleep until adb's device list changes, instead of reading it on a
//! fixed beat.

use std::sync::Arc;
use std::time::Duration;

use tokio::sync::Notify;
use trail_base::{EventStream, OwnedTask, SharedClock};

/// A source of "adb's device list changed" signals: one stream per call, one element per change
/// (`AndroidAdbDeviceTracker::changes` in production, a scripted stream in tests).
pub type AndroidDeviceListChanges = Arc<dyn Fn() -> EventStream<()> + Send + Sync>;

/// Follows one change stream for its lifetime (open it before the first read so a change between
/// the read and the wait is not lost) and coalesces signals: a signal that arrives while nobody
/// waits makes the next `wait` return at once. Dropping it, or [`stop`](Self::stop), drops the
/// stream and, with it, the tracker's socket.
pub struct AndroidDeviceChangeWaiter {
    signal: Arc<Notify>,
    pump: OwnedTask<()>,
    clock: SharedClock,
}

impl AndroidDeviceChangeWaiter {
    pub fn new(mut changes: EventStream<()>, clock: SharedClock) -> Self {
        let signal = Arc::new(Notify::new());
        let pumped = Arc::clone(&signal);
        let pump = OwnedTask::spawn(async move {
            while changes.next().await.is_some() {
                // Keeps at most one permit, so signals nobody waits for coalesce.
                pumped.notify_one();
            }
        });
        Self { signal, pump, clock }
    }

    /// Returns on the next signal or after `timeout`. Cancelling is dropping the future.
    pub async fn wait(&self, timeout: Duration) {
        tokio::select! {
            biased;
            () = self.signal.notified() => {}
            () = self.clock.sleep_for(timeout) => {}
        }
    }

    pub fn stop(&self) {
        self.pump.cancel();
    }
}
