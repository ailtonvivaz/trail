//! Whether anyone watches a Session's application context.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use trail_base::{Buffering, EventSender, EventStream, event_stream};

#[derive(Default)]
struct State {
    watchers: usize,
    subscribers: HashMap<u64, EventSender<()>>,
    next_subscriber: u64,
    finished: bool,
}

/// Whether anyone watches a Session's application context (a client subscribed to its snapshots).
/// A platform whose context is read by polling (the physical iPhone) reads at its shortest cadence
/// while watched, so a change made on the device shows at once, and backs off when nobody looks. A
/// platform with push events ignores it.
#[derive(Default)]
pub struct ApplicationContextDemand {
    state: Arc<Mutex<State>>,
}

fn lock(state: &Mutex<State>) -> MutexGuard<'_, State> {
    // Every update is complete before the lock is released.
    state.lock().unwrap_or_else(PoisonError::into_inner)
}

impl ApplicationContextDemand {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn is_watched(&self) -> bool {
        lock(&self.state).watchers > 0
    }

    /// Signals each time the context goes from unwatched to watched or back.
    pub fn changes(&self) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let mut state = lock(&self.state);
        if state.finished {
            return stream;
        }
        state.next_subscriber += 1;
        let id = state.next_subscriber;
        let weak = Arc::downgrade(&self.state);
        sender.on_termination(move |_| {
            if let Some(state) = weak.upgrade() {
                // Dropped after the lock: ending the stream runs this handler again.
                let removed = lock(&state).subscribers.remove(&id);
                drop(removed);
            }
        });
        state.subscribers.insert(id, sender);
        stream
    }

    pub(crate) fn set_watchers(&self, count: usize) {
        let mut state = lock(&self.state);
        let was = state.watchers > 0;
        state.watchers = count;
        if was == (count > 0) {
            return;
        }
        let subscribers: Vec<_> = state.subscribers.values().cloned().collect();
        drop(state);
        for subscriber in subscribers {
            subscriber.send(());
        }
    }

    pub(crate) fn finish(&self) {
        let subscribers: Vec<_> = {
            let mut state = lock(&self.state);
            state.finished = true;
            state
                .subscribers
                .drain()
                .map(|(_, sender)| sender)
                .collect()
        };
        for subscriber in subscribers {
            subscriber.finish();
        }
    }
}
