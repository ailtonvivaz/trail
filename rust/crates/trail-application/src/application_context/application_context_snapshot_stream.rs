//! A session-scoped, read-only view of application-context changes.
//!
//! Every subscriber receives the current snapshot immediately. Slow subscribers retain only the
//! newest unread snapshot, so observation cannot apply backpressure to the device runtime.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use trail_base::{Buffering, EventSender, EventStream, event_stream};
use trail_runtime::ApplicationSelectionKey;

use super::application_context::ApplicationContextSnapshot;
use super::application_context_demand::ApplicationContextDemand;

pub type ApplicationContextSnapshotStream = EventStream<ApplicationContextSnapshot>;

struct Subscriber {
    key: ApplicationSelectionKey,
    sender: EventSender<ApplicationContextSnapshot>,
}

#[derive(Default)]
struct State {
    subscribers: HashMap<u64, Subscriber>,
    next_subscriber: u64,
    finished: bool,
}

#[derive(Default)]
struct Shared {
    state: Mutex<State>,
    /// Watched while at least one subscriber holds a stream.
    demand: Arc<ApplicationContextDemand>,
}

impl Shared {
    fn lock(&self) -> MutexGuard<'_, State> {
        // Every update is complete before the lock is released.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn count(&self) -> usize {
        self.lock().subscribers.len()
    }

    fn remove(&self, id: u64) {
        // Dropped after the lock: ending the stream runs the termination handler again.
        let removed = self.lock().subscribers.remove(&id);
        drop(removed);
        self.demand.set_watchers(self.count());
    }
}

#[derive(Default)]
pub(crate) struct ApplicationContextSnapshotHub {
    shared: Arc<Shared>,
}

impl ApplicationContextSnapshotHub {
    pub fn demand(&self) -> Arc<ApplicationContextDemand> {
        self.shared.demand.clone()
    }

    pub fn subscribe(
        &self,
        initial: ApplicationContextSnapshot,
        key: ApplicationSelectionKey,
    ) -> ApplicationContextSnapshotStream {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let mut state = self.shared.lock();
        if state.finished {
            sender.send(initial);
            sender.finish();
            return stream;
        }
        state.next_subscriber += 1;
        let id = state.next_subscriber;
        let shared = Arc::downgrade(&self.shared);
        sender.on_termination(move |_| {
            if let Some(shared) = shared.upgrade() {
                shared.remove(id);
            }
        });
        sender.send(initial);
        state.subscribers.insert(id, Subscriber { key, sender });
        drop(state);
        self.shared.demand.set_watchers(self.subscriber_count());
        stream
    }

    pub fn publish(
        &self,
        snapshot: impl Fn(&ApplicationSelectionKey) -> ApplicationContextSnapshot,
    ) {
        let subscribers: Vec<_> = {
            let state = self.shared.lock();
            if state.finished {
                return;
            }
            state
                .subscribers
                .values()
                .map(|s| (s.key.clone(), s.sender.clone()))
                .collect()
        };
        for (key, sender) in subscribers {
            sender.send(snapshot(&key));
        }
    }

    pub fn finish(
        &self,
        snapshot: impl Fn(&ApplicationSelectionKey) -> ApplicationContextSnapshot,
    ) {
        let subscribers: Vec<_> = {
            let mut state = self.shared.lock();
            if state.finished {
                return;
            }
            state.finished = true;
            state.subscribers.drain().map(|(_, s)| s).collect()
        };
        self.shared.demand.set_watchers(0);
        self.shared.demand.finish();
        for subscriber in subscribers {
            subscriber.sender.send(snapshot(&subscriber.key));
            subscriber.sender.finish();
        }
    }

    pub fn subscriber_count(&self) -> usize {
        self.shared.count()
    }
}
