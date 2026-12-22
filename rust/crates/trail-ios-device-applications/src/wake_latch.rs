//! A wake-up that is never lost: `signal` before `wait` makes the next `wait` return at once.

use tokio::sync::Notify;
use trail_base::RuntimeClock;

#[derive(Default)]
pub(crate) struct IosDeviceWakeLatch {
    wake: Notify,
}

impl IosDeviceWakeLatch {
    /// Leaves the wake-up pending until one wait takes it.
    pub(crate) fn signal(&self) {
        self.wake.notify_one();
    }

    /// Waits up to `nanoseconds` on `clock`; true when a signal ended the wait.
    pub(crate) async fn wait(&self, nanoseconds: u64, clock: &dyn RuntimeClock) -> bool {
        let deadline = clock.now().saturating_add(nanoseconds);
        // Signal first: a pending wake-up wins over a deadline already reached. A wait dropped
        // after it was woken hands the wake-up on to the next one.
        tokio::select! {
            biased;
            () = self.wake.notified() => true,
            () = clock.sleep_until(deadline) => false,
        }
    }
}
