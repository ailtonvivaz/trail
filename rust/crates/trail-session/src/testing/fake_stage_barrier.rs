//! A gate a fake stage passes through, which a test closes to hold an operation at that stage.

use std::sync::{Mutex, MutexGuard, PoisonError};

use tokio::sync::oneshot;

struct BarrierState {
    open: bool,
    arrivals: usize,
    blocked: Vec<oneshot::Sender<()>>,
    observers: Vec<(usize, oneshot::Sender<()>)>,
}

/// Counts arrivals and, while closed, holds every arrival until it opens.
pub struct FakeStageBarrier {
    state: Mutex<BarrierState>,
}

impl Default for FakeStageBarrier {
    fn default() -> Self {
        Self::new(true)
    }
}

impl FakeStageBarrier {
    pub fn new(open: bool) -> Self {
        Self { state: Mutex::new(BarrierState { open, arrivals: 0, blocked: Vec::new(), observers: Vec::new() }) }
    }

    fn lock(&self) -> MutexGuard<'_, BarrierState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn close(&self) {
        self.lock().open = false;
    }

    pub fn open(&self) {
        let blocked = {
            let mut state = self.lock();
            state.open = true;
            std::mem::take(&mut state.blocked)
        };
        for waiter in blocked {
            // An arrival whose operation went away needs no release.
            let _ = waiter.send(());
        }
    }

    pub async fn arrive_and_wait(&self) {
        let blocked = {
            let mut state = self.lock();
            state.arrivals += 1;
            let arrivals = state.arrivals;
            let (ready, waiting): (Vec<_>, Vec<_>) =
                std::mem::take(&mut state.observers).into_iter().partition(|(count, _)| *count <= arrivals);
            state.observers = waiting;
            for (_, observer) in ready {
                let _ = observer.send(());
            }
            if state.open {
                return;
            }
            let (sender, receiver) = oneshot::channel();
            state.blocked.push(sender);
            receiver
        };
        // The sender only goes away by being released.
        let _ = blocked.await;
    }

    pub async fn wait_for_arrivals(&self, count: usize) {
        let observed = {
            let mut state = self.lock();
            if state.arrivals >= count {
                return;
            }
            let (sender, receiver) = oneshot::channel();
            state.observers.push((count, sender));
            receiver
        };
        let _ = observed.await;
    }

    pub fn arrivals(&self) -> usize {
        self.lock().arrivals
    }

    /// Arrivals held and observers waiting, for the fake's resource ledger.
    pub(crate) fn pending_resource_counts(&self) -> (usize, usize) {
        let state = self.lock();
        (state.blocked.len(), state.observers.len())
    }
}
