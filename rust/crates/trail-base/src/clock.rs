//! Monotonic time behind a trait, so every deadline, grace and poll follows an injected clock and
//! a test moves time instead of waiting.

use async_trait::async_trait;
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

/// Monotonic nanoseconds since an origin fixed for the life of the process.
///
/// Dropping the future of `sleep_until` cancels the sleep.
#[async_trait]
pub trait RuntimeClock: Send + Sync {
    fn now(&self) -> u64;
    async fn sleep_until(&self, deadline_nanoseconds: u64);

    /// Sleeps `duration` on this clock.
    async fn sleep_for(&self, duration: Duration) {
        self.sleep_until(monotonic_deadline(duration, self.now())).await;
    }
}

pub type SharedClock = Arc<dyn RuntimeClock>;

/// `now` plus `duration` in a clock's nanoseconds, saturating instead of overflowing.
pub fn monotonic_deadline(duration: Duration, now: u64) -> u64 {
    u64::try_from(duration.as_nanos()).map_or(u64::MAX, |span| now.saturating_add(span))
}

/// The system's continuous clock.
#[derive(Debug, Clone, Copy, Default)]
pub struct ContinuousRuntimeClock;

impl ContinuousRuntimeClock {
    pub fn shared() -> SharedClock {
        Arc::new(Self)
    }

    fn origin() -> Instant {
        static ORIGIN: OnceLock<Instant> = OnceLock::new();
        *ORIGIN.get_or_init(Instant::now)
    }
}

#[async_trait]
impl RuntimeClock for ContinuousRuntimeClock {
    fn now(&self) -> u64 {
        u64::try_from(Self::origin().elapsed().as_nanos()).unwrap_or(u64::MAX)
    }

    async fn sleep_until(&self, deadline_nanoseconds: u64) {
        let now = self.now();
        if deadline_nanoseconds > now {
            tokio::time::sleep(Duration::from_nanos(deadline_nanoseconds - now)).await;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_deadline_saturates_instead_of_overflowing() {
        assert_eq!(monotonic_deadline(Duration::from_secs(1), 5), 1_000_000_005);
        assert_eq!(monotonic_deadline(Duration::from_secs(1), u64::MAX - 1), u64::MAX);
        assert_eq!(monotonic_deadline(Duration::MAX, 0), u64::MAX);
    }

    #[tokio::test]
    async fn the_continuous_clock_moves_forward_and_a_past_deadline_returns_at_once() {
        let clock = ContinuousRuntimeClock;
        let before = clock.now();
        clock.sleep_until(before).await;
        clock.sleep_until(clock.now() + 1_000_000).await;
        assert!(clock.now() >= before + 1_000_000);
    }
}
