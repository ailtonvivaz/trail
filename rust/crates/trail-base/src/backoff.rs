/// A delay that doubles on every step up to a ceiling, for anything that retries or re-reads a
/// device on its own (a Session reopened in a loop, a degraded pull, a poll that sees no change).
/// One shared rule, so a cadence never stays at its shortest while the device answers badly or
/// nothing changes.
///
/// The owner keeps it and calls [`next_delay`](Self::next_delay) for the delay to wait now, and
/// [`reset`](Self::reset) when the thing it waits for went well (a stable Session, a fresh reading
/// that changed).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct RetryBackoff {
    pub initial_nanoseconds: u64,
    pub ceiling_nanoseconds: u64,
    /// Share of each delay drawn at random and taken off it (0 = none, 0.2 = up to 20% shorter),
    /// so several devices retrying together drift apart.
    pub jitter: f64,
    attempts: u32,
}

impl RetryBackoff {
    pub fn new(initial_nanoseconds: u64, ceiling_nanoseconds: u64, jitter: f64) -> Self {
        let initial_nanoseconds = initial_nanoseconds.max(1);
        Self {
            initial_nanoseconds,
            ceiling_nanoseconds: ceiling_nanoseconds.max(initial_nanoseconds),
            jitter: if jitter.is_nan() { 0.0 } else { jitter.clamp(0.0, 1.0) },
            attempts: 0,
        }
    }

    /// How many delays were handed out since the last reset.
    pub fn attempts(&self) -> u32 {
        self.attempts
    }

    /// The delay before the next try without jitter: `initial * 2^attempts`, capped.
    pub fn current_nanoseconds(&self) -> u64 {
        let factor = 1u64 << self.attempts.min(40);
        self.initial_nanoseconds
            .checked_mul(factor)
            .map_or(self.ceiling_nanoseconds, |scaled| scaled.min(self.ceiling_nanoseconds))
    }

    /// The delay to wait now, and one step further for the next call. `random` in `0..1` picks the
    /// jitter.
    pub fn next_delay_with(&mut self, random: f64) -> u64 {
        let base = self.current_nanoseconds();
        self.attempts = self.attempts.wrapping_add(1);
        if self.jitter <= 0.0 {
            return base;
        }
        let cut = base as f64 * self.jitter * random.clamp(0.0, 1.0);
        base.saturating_sub(cut as u64).max(1)
    }

    /// [`next_delay_with`](Self::next_delay_with) with a random draw.
    pub fn next_delay(&mut self) -> u64 {
        // A UUID's random bits are enough to spread retries; no other randomness is needed here.
        let draw = (uuid::Uuid::new_v4().as_u128() & u128::from(u32::MAX)) as f64 / f64::from(u32::MAX);
        self.next_delay_with(draw)
    }

    /// Back to the initial delay.
    pub fn reset(&mut self) {
        self.attempts = 0;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn doubles_up_to_the_ceiling_and_starts_over() {
        let mut backoff = RetryBackoff::new(5, 60, 0.0);
        let delays: Vec<u64> = (0..6).map(|_| backoff.next_delay_with(0.0)).collect();
        assert_eq!(delays, [5, 10, 20, 40, 60, 60]);
        assert_eq!(backoff.attempts(), 6);
        backoff.reset();
        assert_eq!(backoff.next_delay_with(0.0), 5);
    }

    #[test]
    fn jitter_only_shortens_and_never_reaches_zero() {
        let mut backoff = RetryBackoff::new(100, 100, 0.2);
        assert_eq!(backoff.next_delay_with(1.0), 80);
        assert_eq!(backoff.next_delay_with(0.0), 100);
        let mut tiny = RetryBackoff::new(1, 1, 1.0);
        assert_eq!(tiny.next_delay_with(1.0), 1);
    }

    #[test]
    fn a_huge_initial_delay_does_not_overflow() {
        let mut backoff = RetryBackoff::new(u64::MAX / 2, u64::MAX, 0.0);
        for _ in 0..50 {
            backoff.next_delay_with(0.0);
        }
        assert_eq!(backoff.current_nanoseconds(), u64::MAX);
    }
}
