//! Who takes and lets go of each device's Session, for who-uses-the-device.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, PoisonError};

use trail_base::{Buffering, EventSender, EventStream, event_stream};
use trail_session::{SessionLeaseChange, SessionLeaseChangeSink};

#[derive(Default)]
struct Listeners {
    next_id: u64,
    senders: HashMap<u64, EventSender<SessionLeaseChange>>,
}

/// Fans every `SessionLeaseChange` out. Every change reaches every listener (unbounded, few and
/// small): a lease taken and let go between two reads still shows its client.
#[derive(Default)]
pub struct DaemonLeaseChangeFeed {
    listeners: Arc<Mutex<Listeners>>,
}

impl DaemonLeaseChangeFeed {
    pub fn new() -> Self {
        Self::default()
    }

    /// Every change from now on, until the caller drops the stream.
    pub fn changes(&self) -> EventStream<SessionLeaseChange> {
        let (sender, stream) = event_stream(Buffering::Unbounded);
        let id = {
            let mut listeners = self.listeners.lock().unwrap_or_else(PoisonError::into_inner);
            listeners.next_id += 1;
            let id = listeners.next_id;
            listeners.senders.insert(id, sender.clone());
            id
        };
        let listeners = Arc::downgrade(&self.listeners);
        sender.on_termination(move |_| {
            if let Some(listeners) = listeners.upgrade() {
                let removed = listeners.lock().unwrap_or_else(PoisonError::into_inner).senders.remove(&id);
                drop(removed);
            }
        });
        stream
    }
}

impl SessionLeaseChangeSink for DaemonLeaseChangeFeed {
    fn record(&self, change: SessionLeaseChange) {
        let senders: Vec<_> =
            self.listeners.lock().unwrap_or_else(PoisonError::into_inner).senders.values().cloned().collect();
        for sender in senders {
            sender.send(change.clone());
        }
    }
}
