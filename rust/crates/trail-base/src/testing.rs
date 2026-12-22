//! Fakes shared by the tests of every crate: a clock moved by hand and ids that count.

use crate::clock::RuntimeClock;
use crate::ids::RuntimeIdGenerator;
use async_trait::async_trait;
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, MutexGuard};
use tokio::sync::{Notify, oneshot};

struct Waiter {
    deadline: u64,
    wake: oneshot::Sender<()>,
}

struct State {
    now: u64,
    next_waiter: u64,
    waiters: HashMap<u64, Waiter>,
}

/// A clock that only moves when a test moves it.
pub struct FakeRuntimeClock {
    state: Mutex<State>,
    /// Signalled each time a sleep parks.
    parked: Notify,
}

impl FakeRuntimeClock {
    pub fn new(now: u64) -> Self {
        Self {
            state: Mutex::new(State { now, next_waiter: 0, waiters: HashMap::new() }),
            parked: Notify::new(),
        }
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub fn advance_by(&self, nanoseconds: u64) {
        let target = self.lock().now.saturating_add(nanoseconds);
        self.advance_to(target);
    }

    /// Moves time forward and wakes the sleeps that are now due.
    pub fn advance_to(&self, target: u64) {
        let due: Vec<Waiter> = {
            let mut state = self.lock();
            state.now = state.now.max(target);
            let now = state.now;
            let ids: Vec<u64> =
                state.waiters.iter().filter(|(_, waiter)| waiter.deadline <= now).map(|(id, _)| *id).collect();
            ids.into_iter().filter_map(|id| state.waiters.remove(&id)).collect()
        };
        for waiter in due {
            // The sleeper may have been dropped just now; then nobody needs waking.
            let _ = waiter.wake.send(());
        }
    }

    pub fn pending_sleeps(&self) -> usize {
        self.lock().waiters.len()
    }

    pub async fn wait_for_pending_sleeps(&self, count: usize) {
        self.wait_for(|state| state.waiters.len() >= count).await;
    }

    /// Waits until some task sleeps until exactly `deadline`, which a test that knows the instants
    /// a polling loop wakes at uses to step it, rather than a sleep count that any other sleeper
    /// parked on the clock (a timeout guard) also satisfies.
    ///
    /// # Panics
    /// When the clock already reached `deadline`: such a sleep returns without parking, so waiting
    /// for one would never end.
    pub async fn wait_for_sleep_until(&self, deadline: u64) {
        assert!(deadline > self.now(), "no sleep parks until an instant the clock already reached");
        self.wait_for(|state| state.waiters.values().any(|waiter| waiter.deadline == deadline)).await;
    }

    /// Waits for a sleep until exactly `deadline`, then moves time there and wakes it.
    pub async fn advance_to_sleep_until(&self, deadline: u64) {
        self.wait_for_sleep_until(deadline).await;
        self.advance_to(deadline);
    }

    async fn wait_for(&self, satisfied: impl Fn(&State) -> bool) {
        loop {
            // Created before the check: a sleep that parks in between still wakes it.
            let parked = self.parked.notified();
            if satisfied(&self.lock()) {
                return;
            }
            parked.await;
        }
    }
}

/// Removes a sleep whose future was dropped, so a cancelled sleep is not a pending one.
struct Registration<'a> {
    clock: &'a FakeRuntimeClock,
    id: u64,
}

impl Drop for Registration<'_> {
    fn drop(&mut self) {
        self.clock.lock().waiters.remove(&self.id);
    }
}

#[async_trait]
impl RuntimeClock for FakeRuntimeClock {
    fn now(&self) -> u64 {
        self.lock().now
    }

    async fn sleep_until(&self, deadline_nanoseconds: u64) {
        let (wake, woken) = oneshot::channel();
        let registration = {
            let mut state = self.lock();
            if deadline_nanoseconds <= state.now {
                return;
            }
            state.next_waiter += 1;
            let id = state.next_waiter;
            state.waiters.insert(id, Waiter { deadline: deadline_nanoseconds, wake });
            Registration { clock: self, id }
        };
        self.parked.notify_waiters();
        // The sender only goes away by waking this sleep.
        let _ = woken.await;
        drop(registration);
    }
}

/// `<prefix>-1`, `<prefix>-2`, ...
#[derive(Debug, Default)]
pub struct FakeIdGenerator(AtomicU64);

impl FakeIdGenerator {
    pub fn new() -> Self {
        Self::default()
    }
}

impl RuntimeIdGenerator for FakeIdGenerator {
    fn make_id(&self, prefix: &str) -> String {
        format!("{prefix}-{}", self.0.fetch_add(1, Ordering::Relaxed) + 1)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    #[tokio::test]
    async fn advancing_the_clock_wakes_only_the_sleeps_that_are_due() {
        let clock = Arc::new(FakeRuntimeClock::new(10));
        let sleep = |deadline| {
            let clock = clock.clone();
            tokio::spawn(async move { clock.sleep_until(deadline).await })
        };
        let first = sleep(20);
        let second = sleep(30);
        clock.wait_for_pending_sleeps(2).await;

        clock.advance_to(20);
        first.await.unwrap();
        assert_eq!(clock.pending_sleeps(), 1);
        clock.advance_to(30);
        second.await.unwrap();
        assert_eq!(clock.pending_sleeps(), 0);
    }

    #[tokio::test]
    async fn stepping_to_a_sleep_ignores_sleeps_parked_until_another_instant() {
        let clock = Arc::new(FakeRuntimeClock::new(0));
        let sleep = |deadline| {
            let clock = clock.clone();
            tokio::spawn(async move { clock.sleep_until(deadline).await })
        };
        // A timeout guard parked on the same clock must not count as the sleep being stepped.
        let guard = sleep(1_000);
        clock.wait_for_pending_sleeps(1).await;
        let poll = sleep(10);

        clock.advance_to_sleep_until(10).await;
        poll.await.unwrap();
        assert_eq!(clock.now(), 10);
        assert_eq!(clock.pending_sleeps(), 1);

        guard.abort();
        assert!(guard.await.unwrap_err().is_cancelled());
        assert_eq!(clock.pending_sleeps(), 0);
    }

    #[test]
    fn fake_ids_count() {
        let ids = FakeIdGenerator::new();
        assert_eq!(ids.make_id("session"), "session-1");
        assert_eq!(ids.make_id("lease"), "lease-2");
    }
}
