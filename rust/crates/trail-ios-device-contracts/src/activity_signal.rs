//! The signals of "Trail acted on this device".

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use trail_base::{Buffering, EventSender, EventStream, event_stream};
use trail_ios_shared::IosSignalBroadcast;

/// A launch, an activation, a URL or an input action. A value-less signal fanned out to any number of
/// subscribers (latest-only each). The application context reads the foreground again on it, and the
/// log companion looks at the selected app's process; nothing polls for it.
///
/// One per Session connection; `fire()` is cheap and never blocks, so the actions call it
/// unconditionally after they ran (delivered or not: either may have started a process).
#[derive(Default)]
pub struct IosDeviceActivitySignal {
    broadcast: IosSignalBroadcast,
}

impl IosDeviceActivitySignal {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn subscribe(&self) -> EventStream<()> {
        self.broadcast.subscribe()
    }

    pub fn fire(&self) {
        self.broadcast.signal();
    }

    /// Ends every subscriber's stream; later subscribers get an ended one.
    pub fn finish(&self) {
        self.broadcast.finish();
    }
}

/// An action of Trail that may have started a process: a launch or an activation (with the pid the
/// device answered, when it did) or a URL opened (no pid: the app that handles it is the device's
/// choice).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosDeviceProcessStart {
    pub application_id: Option<String>,
    pub pid: Option<u32>,
    /// The launched executable's path in its bundle, when the device gave one.
    pub executable: Option<String>,
}

impl IosDeviceProcessStart {
    pub fn new(application_id: Option<String>, pid: Option<u32>, executable: Option<String>) -> Self {
        Self { application_id, pid, executable: executable.filter(|executable| !executable.is_empty()) }
    }
}

#[derive(Default)]
struct State {
    subscribers: HashMap<u64, EventSender<IosDeviceProcessStart>>,
    next_subscriber: u64,
    finished: bool,
}

fn lock(state: &Mutex<State>) -> MutexGuard<'_, State> {
    state.lock().unwrap_or_else(PoisonError::into_inner)
}

/// The process-start actions of Trail, fanned out with their value (every subscriber gets every
/// start, in order, the newest 16 buffered). The crash watch's cue: an input action (a tap, a key)
/// does not start a process by itself, and one that opens an app shows in the foreground reading.
#[derive(Default)]
pub struct IosDeviceProcessStartSignal {
    state: Arc<Mutex<State>>,
}

impl IosDeviceProcessStartSignal {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn subscribe(&self) -> EventStream<IosDeviceProcessStart> {
        let (sender, stream) = event_stream(Buffering::Newest(16));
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

    pub fn fire(&self, start: IosDeviceProcessStart) {
        let subscribers: Vec<_> = lock(&self.state).subscribers.values().cloned().collect();
        for subscriber in subscribers {
            subscriber.send(start.clone());
        }
    }

    /// Ends every subscriber's stream; later subscribers get an ended one.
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
