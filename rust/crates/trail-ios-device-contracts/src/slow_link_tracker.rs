use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use trail_device::SafeDiagnostic;

/// Counts the timeouts in a row that left the tunnel alive. At the threshold the device reports the
/// `slow_link` diagnostic; any answer resets it. One per device generation, so a new Session starts
/// clean.
pub struct IosDeviceSlowLinkTracker {
    threshold: usize,
    on_change: Arc<dyn Fn() + Send + Sync>,
    timeouts: Mutex<usize>,
}

impl Default for IosDeviceSlowLinkTracker {
    fn default() -> Self {
        Self::new(Self::DEFAULT_THRESHOLD, Arc::new(|| {}))
    }
}

impl IosDeviceSlowLinkTracker {
    pub const DEFAULT_THRESHOLD: usize = 3;
    /// `SafeDiagnostic.code` the device carries while its link is slow.
    pub const DIAGNOSTIC_CODE: &'static str = "slow_link";

    /// `on_change` is called after `is_slow` flips, outside the lock; it must not block.
    pub fn new(threshold: usize, on_change: Arc<dyn Fn() + Send + Sync>) -> Self {
        Self { threshold: threshold.max(1), on_change, timeouts: Mutex::new(0) }
    }

    pub fn is_slow(&self) -> bool {
        *self.lock() >= self.threshold
    }

    pub fn record_timeout(&self) {
        let flipped = {
            let mut count = self.lock();
            *count += 1;
            *count == self.threshold
        };
        if flipped {
            (self.on_change)();
        }
    }

    pub fn record_success(&self) {
        let flipped = std::mem::take(&mut *self.lock()) >= self.threshold;
        if flipped {
            (self.on_change)();
        }
    }

    pub fn diagnostic() -> SafeDiagnostic {
        SafeDiagnostic::new(
            Self::DIAGNOSTIC_CODE,
            "The connection to the device is slow: its calls keep timing out.",
            Vec::new(),
        )
    }

    fn lock(&self) -> MutexGuard<'_, usize> {
        self.timeouts.lock().unwrap_or_else(PoisonError::into_inner)
    }
}
