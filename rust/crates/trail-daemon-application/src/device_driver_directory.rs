//! The daemon's one view of who uses each device.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};

use trail_base::{Buffering, ChangeSignal, DeviceId, EventSender, EventStream, OwnedTask, SharedClock, event_stream};
use trail_daemon_runtime::DaemonRuntimeService;
use trail_runtime::SessionSnapshot;
use trail_session::{DeviceControlChanges, DeviceControlHolder, SessionLeaseChange};
use trail_wire::DeviceDriverEntry;

use crate::DeviceDriverPresence;

/// The clients of a device and the agent that controls it.
#[derive(Debug, Clone, PartialEq)]
pub struct DeviceDriverSnapshot {
    pub drivers: Vec<DeviceDriverEntry>,
    pub controller: Option<DeviceControlHolder>,
}

/// Where the directory learns of Sessions and control. Reading never touches a device.
pub trait DeviceDriverSource: Send + Sync {
    fn lease_changes(&self) -> EventStream<SessionLeaseChange>;
    fn sessions(&self) -> Vec<SessionSnapshot>;
    fn control_holder(&self, device_id: &DeviceId) -> Option<DeviceControlHolder>;
    /// `None` where nothing reserves control.
    fn control_changes(&self) -> Option<DeviceControlChanges>;
}

impl DeviceDriverSource for DaemonRuntimeService {
    fn lease_changes(&self) -> EventStream<SessionLeaseChange> {
        self.lease_changes().changes()
    }

    fn sessions(&self) -> Vec<SessionSnapshot> {
        self.session_snapshots()
    }

    fn control_holder(&self, device_id: &DeviceId) -> Option<DeviceControlHolder> {
        self.device_control_holder(device_id)
    }

    fn control_changes(&self) -> Option<DeviceControlChanges> {
        Some(self.device_control_changes())
    }
}

#[derive(Default)]
struct State {
    presence: DeviceDriverPresence,
    listeners: HashMap<DeviceId, HashMap<u64, EventSender<DeviceDriverSnapshot>>>,
    next_listener: u64,
    /// Follow the leases and the control reservations from the first use on.
    follows: Vec<OwnedTask<()>>,
    has_started: bool,
    /// The grace deadline armed now.
    deadline: Option<(u64, OwnedTask<()>)>,
    /// Daemon shutdown: nothing follows again and every new feed ends at once.
    stopped: bool,
}

/// Behind the `deviceDrivers` topic and its REST twin. Starts on first use, then follows every
/// lease taken and let go for the daemon's life (no timer but the grace deadline); never reads a
/// device and never opens a Session.
pub struct DeviceDriverDirectory {
    me: Weak<Self>,
    source: Arc<dyn DeviceDriverSource>,
    clock: SharedClock,
    state: Mutex<State>,
    /// Ticks whenever the drivers of any device changed.
    any_change: ChangeSignal<()>,
}

impl DeviceDriverDirectory {
    pub fn new(clock: SharedClock, source: Arc<dyn DeviceDriverSource>) -> Arc<Self> {
        Arc::new_cyclic(|me| Self {
            me: me.clone(),
            source,
            clock,
            state: Mutex::default(),
            any_change: ChangeSignal::new(),
        })
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The clients using `device_id` now.
    pub fn drivers(&self, device_id: &DeviceId) -> Vec<DeviceDriverEntry> {
        self.started().presence.drivers(device_id)
    }

    /// Both the drivers and the current single-agent exclusive controller of `device_id`.
    pub fn snapshot(&self, device_id: &DeviceId) -> DeviceDriverSnapshot {
        self.snapshot_in(&self.started(), device_id)
    }

    fn snapshot_in(&self, state: &State, device_id: &DeviceId) -> DeviceDriverSnapshot {
        DeviceDriverSnapshot {
            drivers: state.presence.drivers(device_id),
            controller: self.source.control_holder(device_id),
        }
    }

    /// The clients using every device that has any now.
    pub fn all_drivers(&self) -> HashMap<DeviceId, Vec<DeviceDriverEntry>> {
        self.started().presence.all_drivers()
    }

    /// Immediately drops a client's lingering grace on `device_id` and pushes the updated snapshot.
    pub fn clear_grace(&self, device_id: &DeviceId, instance_id: &str) {
        let mut state = self.started();
        if state.presence.clear_grace(device_id, instance_id) {
            self.settle(&mut state, &HashSet::from([device_id.clone()]));
        }
    }

    /// The clients and controller of `device_id` now, then every change, until the stream is
    /// dropped.
    pub fn changes(&self, device_id: &DeviceId) -> EventStream<DeviceDriverSnapshot> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let mut state = self.started();
        if state.stopped {
            sender.finish();
            return stream;
        }
        sender.send(self.snapshot_in(&state, device_id));
        state.next_listener += 1;
        let id = state.next_listener;
        state.listeners.entry(device_id.clone()).or_default().insert(id, sender.clone());
        drop(state);
        let (me, device_id) = (self.me.clone(), device_id.clone());
        sender.on_termination(move |_| {
            if let Some(directory) = me.upgrade() {
                let removed = directory.remove_listener(id, &device_id);
                drop(removed);
            }
        });
        stream
    }

    fn remove_listener(&self, id: u64, device_id: &DeviceId) -> Option<EventSender<DeviceDriverSnapshot>> {
        let mut state = self.state();
        let listeners = state.listeners.get_mut(device_id)?;
        let removed = listeners.remove(&id);
        if listeners.is_empty() {
            state.listeners.remove(device_id);
        }
        removed
    }

    /// A signal each time the clients of any device changed; following starts with the first call.
    pub fn all_changes(&self) -> EventStream<()> {
        let changes = self.any_change.changes(None);
        drop(self.started());
        changes
    }

    /// Stops following the Session lifecycle (daemon shutdown).
    pub fn stop(&self) {
        let (follows, deadline, listeners) = {
            let mut state = self.state();
            state.stopped = true;
            (std::mem::take(&mut state.follows), state.deadline.take(), std::mem::take(&mut state.listeners))
        };
        drop((follows, deadline));
        for sender in listeners.into_values().flat_map(HashMap::into_values) {
            sender.finish();
        }
    }

    /// Starts following once: the leases held now, before answering, then every change.
    fn started(&self) -> MutexGuard<'_, State> {
        let mut state = self.state();
        if state.has_started || state.stopped {
            return state;
        }
        state.has_started = true;
        // Changes first, then the Sessions as they are: a lease taken while they are read is in
        // both, and recording it twice changes nothing.
        let mut leases = self.source.lease_changes();
        let control = self.source.control_changes();
        let changed = state.presence.apply(&self.source.sessions(), self.clock.now());
        self.settle(&mut state, &changed);
        let me = self.me.clone();
        state.follows.push(OwnedTask::spawn(async move {
            while let Some(change) = leases.next().await {
                let Some(directory) = me.upgrade() else { break };
                let mut state = directory.state();
                let changed = state.presence.record(&change, directory.clock.now());
                directory.settle(&mut state, &changed);
            }
        }));
        if let Some(mut control) = control {
            let me = self.me.clone();
            state.follows.push(OwnedTask::spawn(async move {
                while let Some(changed) = control.next().await {
                    let Some(directory) = me.upgrade() else { break };
                    let mut state = directory.state();
                    directory.settle(&mut state, &changed);
                }
            }));
        }
        state
    }

    /// Tells the listeners of `changed` and arms the next grace deadline.
    fn settle(&self, state: &mut State, changed: &HashSet<DeviceId>) {
        if state.stopped {
            return;
        }
        if !changed.is_empty() {
            self.any_change.notify_all();
        }
        for device_id in changed {
            let Some(listeners) = state.listeners.get(device_id).filter(|listeners| !listeners.is_empty()) else {
                continue;
            };
            let snapshot = self.snapshot_in(state, device_id);
            for sender in listeners.values() {
                sender.send(snapshot.clone());
            }
        }
        let Some(next) = state.presence.next_deadline() else {
            state.deadline = None;
            return;
        };
        if state.deadline.as_ref().is_some_and(|(armed, _)| *armed == next) {
            return;
        }
        let (me, clock) = (self.me.clone(), self.clock.clone());
        state.deadline = Some((
            next,
            OwnedTask::spawn(async move {
                clock.sleep_until(next).await;
                if let Some(directory) = me.upgrade() {
                    directory.expire();
                }
            }),
        ));
    }

    fn expire(&self) {
        let mut state = self.state();
        // The task that runs this ends right after: dropping its own handle here is harmless.
        let fired = state.deadline.take();
        let changed = state.presence.expire(self.clock.now());
        self.settle(&mut state, &changed);
        drop(state);
        drop(fired);
    }
}
