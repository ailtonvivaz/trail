use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use trail_base::stream::{Buffering, EventSender, EventStream, event_stream};

#[derive(Default)]
struct State {
    subscribers: HashMap<u64, EventSender<()>>,
    next_subscriber: u64,
    finished: bool,
}

fn lock(state: &Mutex<State>) -> MutexGuard<'_, State> {
    state.lock().unwrap_or_else(PoisonError::into_inner)
}

/// A value-less "read again" signal fanned out to any number of subscribers, latest-only per
/// subscriber. `finish()` ends every stream and refuses later subscribers (they get an ended one).
#[derive(Default)]
pub struct IosSignalBroadcast {
    state: Arc<Mutex<State>>,
}

impl IosSignalBroadcast {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn subscribe(&self) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let (id, registered) = {
            let mut state = lock(&self.state);
            if state.finished {
                drop(state);
                sender.finish();
                return stream;
            }
            state.next_subscriber += 1;
            let id = state.next_subscriber;
            state.subscribers.insert(id, sender.clone());
            (id, sender)
        };
        let state = Arc::downgrade(&self.state);
        registered.on_termination(move |_| {
            if let Some(state) = state.upgrade() {
                // Dropped after the lock: dropping a sender touches its stream.
                let removed = lock(&state).subscribers.remove(&id);
                drop(removed);
            }
        });
        stream
    }

    pub fn signal(&self) {
        let subscribers: Vec<EventSender<()>> = lock(&self.state).subscribers.values().cloned().collect();
        for subscriber in subscribers {
            subscriber.send(());
        }
    }

    pub fn finish(&self) {
        let subscribers = {
            let mut state = lock(&self.state);
            state.finished = true;
            std::mem::take(&mut state.subscribers)
        };
        for subscriber in subscribers.into_values() {
            subscriber.finish();
        }
    }
}
