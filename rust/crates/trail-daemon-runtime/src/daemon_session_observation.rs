//! Pushes the list of Sessions whenever it changes.

use std::collections::HashMap;
use std::fmt;
use std::sync::{Arc, Mutex, PoisonError};

use trail_base::{Buffering, EventSender, EventStream, OwnedTask, Yielded, event_stream};
use trail_runtime::SessionSnapshot;
use trail_session::RuntimeCoordinator;
use trail_stream::{RuntimeLifecycleEvent, RuntimeLifecycleEventSink, RuntimeLifecycleTransition};

#[derive(Debug, Clone, PartialEq)]
pub struct DaemonSessionObservationUpdate {
    pub revision: u64,
    pub snapshots: Vec<SessionSnapshot>,
    pub observed_at_monotonic_nanoseconds: u64,
}

pub struct DaemonSessionObservationSubscription {
    pub daemon_boot_id: String,
    pub initial_snapshots: Vec<SessionSnapshot>,
    pub updates: EventStream<DaemonSessionObservationUpdate>,
    reader: OwnedTask<()>,
}

impl fmt::Debug for DaemonSessionObservationSubscription {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DaemonSessionObservationSubscription")
            .field("sessions", &self.initial_snapshots.len())
            .finish_non_exhaustive()
    }
}

impl DaemonSessionObservationSubscription {
    pub async fn close(self) {
        self.reader.cancel();
        self.reader.value().await;
    }
}

type Wants = fn(&RuntimeLifecycleTransition) -> bool;

struct Listener {
    sender: EventSender<u64>,
    wants: Wants,
}

#[derive(Default)]
struct Listeners {
    next_id: u64,
    entries: HashMap<u64, Listener>,
}

/// Mirrors lifecycle records into bounded wakeups while preserving the configured lifecycle sink.
/// The records remain the Runtime's authority; observers only use them as a cue to read the state.
pub struct DaemonSessionObservationSignalSink {
    downstream: Arc<dyn RuntimeLifecycleEventSink>,
    listeners: Arc<Mutex<Listeners>>,
}

impl DaemonSessionObservationSignalSink {
    pub fn new(downstream: Arc<dyn RuntimeLifecycleEventSink>) -> Self {
        Self { downstream, listeners: Arc::default() }
    }

    /// One signal per lifecycle record the listener wants. The filter runs before the buffer, so a
    /// record it does not want can never displace one it does.
    pub fn signals(&self, wants: Wants) -> EventStream<u64> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let id = {
            let mut listeners = self.listeners.lock().unwrap_or_else(PoisonError::into_inner);
            listeners.next_id += 1;
            let id = listeners.next_id;
            listeners.entries.insert(id, Listener { sender: sender.clone(), wants });
            id
        };
        let listeners = Arc::downgrade(&self.listeners);
        sender.on_termination(move |_| {
            if let Some(listeners) = listeners.upgrade() {
                let removed = listeners.lock().unwrap_or_else(PoisonError::into_inner).entries.remove(&id);
                drop(removed);
            }
        });
        stream
    }
}

impl RuntimeLifecycleEventSink for DaemonSessionObservationSignalSink {
    fn record(&self, event: RuntimeLifecycleEvent) {
        let timestamp = event.timestamp_monotonic_nanoseconds;
        let wanting: Vec<EventSender<u64>> = {
            let listeners = self.listeners.lock().unwrap_or_else(PoisonError::into_inner);
            let wants = |listener: &&Listener| (listener.wants)(&event.transition);
            listeners.entries.values().filter(wants).map(|listener| listener.sender.clone()).collect()
        };
        self.downstream.record(event);
        for sender in wanting {
            sender.send(timestamp);
        }
    }
}

pub struct DaemonSessionObservationSource {
    daemon_boot_id: String,
    runtime: Arc<RuntimeCoordinator>,
    signal_sink: Arc<DaemonSessionObservationSignalSink>,
}

impl DaemonSessionObservationSource {
    pub fn new(
        daemon_boot_id: String,
        runtime: Arc<RuntimeCoordinator>,
        signal_sink: Arc<DaemonSessionObservationSignalSink>,
    ) -> Self {
        Self { daemon_boot_id, runtime, signal_sink }
    }

    pub fn open(&self) -> DaemonSessionObservationSubscription {
        let mut signals = self.signal_sink.signals(|_| true);
        let initial = self.runtime.session_snapshots();
        let (sender, updates) = event_stream(Buffering::Newest(1));
        let runtime = self.runtime.clone();
        let mut previous = initial.clone();
        let reader = OwnedTask::spawn(async move {
            let mut revision: u64 = 1;
            while let Some(observed_at_monotonic_nanoseconds) = signals.next().await {
                let snapshots = runtime.session_snapshots();
                if snapshots == previous {
                    continue;
                }
                previous.clone_from(&snapshots);
                revision = revision.checked_add(1).unwrap_or(1);
                let update = DaemonSessionObservationUpdate { revision, snapshots, observed_at_monotonic_nanoseconds };
                if matches!(sender.send(update), Yielded::Terminated(_)) {
                    break;
                }
            }
        });
        DaemonSessionObservationSubscription {
            daemon_boot_id: self.daemon_boot_id.clone(),
            initial_snapshots: initial,
            updates,
            reader,
        }
    }
}
