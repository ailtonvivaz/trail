//! Time, network and disk as platform setup sees them.

use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use time::OffsetDateTime;
use trail_base::EventStream;
use trail_device::HostDiskSpace;

/// The date and a sleep. Tests drive it by hand. Dropping the future of `sleep` cancels it.
#[async_trait]
pub trait PlatformSetupClock: Send + Sync {
    fn now(&self) -> OffsetDateTime;
    async fn sleep(&self, seconds: f64);
}

pub struct SystemPlatformSetupClock;

#[async_trait]
impl PlatformSetupClock for SystemPlatformSetupClock {
    fn now(&self) -> OffsetDateTime {
        OffsetDateTime::now_utc()
    }

    async fn sleep(&self, seconds: f64) {
        tokio::time::sleep(Duration::from_secs_f64(seconds.max(0.0))).await;
    }
}

/// Whether the host has a usable network path. The stream yields the current state first, then
/// each change. A host that cannot tell has none, and a lost network then shows as a stalled
/// download.
pub trait PlatformSetupNetworkMonitoring: Send + Sync {
    fn reachability(&self) -> EventStream<bool>;
}

/// Free space on the system volume; `None` when the host does not report it.
pub type PlatformSetupDiskSpace = Arc<dyn Fn() -> Option<HostDiskSpace> + Send + Sync>;

/// The watchdog's thresholds, the same for every platform. Seconds throughout.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct PlatformSetupTimings {
    pub watchdog_tick: f64,
    /// No bytes for this long, with network: `stalled`.
    pub stall_after: f64,
    /// Stalled for this long: cancel and fail as `timeout`.
    pub stall_timeout: f64,
    /// No network for this long: cancel and fail as `network`.
    pub network_timeout: f64,
    /// `bytesPerSecond` is reported only after this long of steady progress.
    pub rate_window: f64,
    /// Progress-only changes reach observers at most this often.
    pub progress_interval: f64,
}

impl Default for PlatformSetupTimings {
    fn default() -> Self {
        Self {
            watchdog_tick: 1.0,
            stall_after: 30.0,
            stall_timeout: 5.0 * 60.0,
            network_timeout: 10.0 * 60.0,
            rate_window: 10.0,
            progress_interval: 0.25,
        }
    }
}
