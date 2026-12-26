//! The live relays of the daemon's Session signals.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use tokio::sync::watch;
use trail_base::{Buffering, DeviceId, EventStream, OnDrop, OwnedTask, event_stream};
use trail_session::SessionHandle;

struct Relay {
    device_id: DeviceId,
    task: OwnedTask<()>,
    /// Closes when the relay let go of its lease.
    ended: watch::Receiver<()>,
}

#[derive(Default)]
struct State {
    next_id: u64,
    relays: HashMap<u64, Relay>,
}

/// By device, so a device transition can end them.
#[derive(Clone, Default)]
pub struct DaemonSessionSignalRelays {
    state: Arc<Mutex<State>>,
}

impl DaemonSessionSignalRelays {
    pub fn new() -> Self {
        Self::default()
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// `changes`, holding `handle`'s lease while the returned stream lives: the lease ends when the
    /// source ends, when the consumer drops the stream or when the device's relays are closed.
    pub fn relay<Change: Send + 'static>(
        &self,
        device_id: &DeviceId,
        handle: SessionHandle,
        mut changes: EventStream<Change>,
    ) -> EventStream<Change> {
        let (sender, signals) = event_stream(Buffering::Newest(1));
        let (held, ended) = watch::channel(());
        let mut state = self.state();
        state.next_id += 1;
        let id = state.next_id;
        let relayed = sender.clone();
        let relays = Arc::downgrade(&self.state);
        let task = OwnedTask::spawn(async move {
            // Runs when the source ends and when this task is cancelled alike.
            let _close = OnDrop::new(move || {
                handle.close();
                drop(held);
            });
            while let Some(change) = changes.next().await {
                relayed.send(change);
            }
            drop(changes);
            relayed.finish();
            if let Some(relays) = relays.upgrade() {
                let removed = relays.lock().unwrap_or_else(PoisonError::into_inner).relays.remove(&id);
                drop(removed);
            }
        });
        state.relays.insert(id, Relay { device_id: device_id.clone(), task, ended });
        drop(state);
        let relays = Arc::downgrade(&self.state);
        sender.on_termination(move |_| {
            if let Some(relays) = relays.upgrade() {
                let removed = relays.lock().unwrap_or_else(PoisonError::into_inner).relays.remove(&id);
                drop(removed);
            }
        });
        signals
    }

    /// Cancels the device's relays and waits for each to release its lease.
    pub async fn close(&self, device_id: &DeviceId) {
        let relays: Vec<Relay> = {
            let mut state = self.state();
            let ids: Vec<u64> =
                state.relays.iter().filter(|(_, relay)| relay.device_id == *device_id).map(|(id, _)| *id).collect();
            ids.into_iter().filter_map(|id| state.relays.remove(&id)).collect()
        };
        for relay in &relays {
            relay.task.cancel();
        }
        for mut relay in relays {
            while relay.ended.changed().await.is_ok() {}
        }
    }

    pub fn count(&self) -> usize {
        self.state().relays.len()
    }
}
