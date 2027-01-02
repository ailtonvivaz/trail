//! The latest state each device's owner published, and its changes.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use trail_base::{Buffering, DeviceId, EventSender, EventStream, event_stream};

struct Subscriber<V> {
    device_id: DeviceId,
    sender: EventSender<V>,
}

struct State<V> {
    latest: HashMap<DeviceId, V>,
    next_id: u64,
    subscribers: HashMap<u64, Subscriber<V>>,
}

/// For state topics whose source is the daemon itself (the Camera controller, a Location trip): the
/// owner publishes every change it makes, so a subscriber never reads the device again on a timer.
///
/// A publish equal to the device's latest state is dropped. Each subscriber gets the latest state
/// first (when there is one), then every published change, latest-only.
pub struct DaemonDeviceStateBoard<V> {
    state: Arc<Mutex<State<V>>>,
}

impl<V> Default for DaemonDeviceStateBoard<V> {
    fn default() -> Self {
        Self { state: Arc::new(Mutex::new(State { latest: HashMap::new(), next_id: 0, subscribers: HashMap::new() })) }
    }
}

fn locked<V>(state: &Mutex<State<V>>) -> MutexGuard<'_, State<V>> {
    state.lock().unwrap_or_else(PoisonError::into_inner)
}

impl<V: Clone + PartialEq + Send + 'static> DaemonDeviceStateBoard<V> {
    pub fn new() -> Self {
        Self::default()
    }

    /// The last state published for `device_id`; `None` when its owner never published one.
    pub fn latest(&self, device_id: &DeviceId) -> Option<V> {
        locked(&self.state).latest.get(device_id).cloned()
    }

    /// Retire the replay value once the owner has disposed of this identity.
    pub fn forget(&self, device_id: &DeviceId) {
        locked(&self.state).latest.remove(device_id);
    }

    /// Records `value` as the device's state and tells its subscribers, unless it did not change.
    /// Delivered under the lock, so two publishes of one device reach every subscriber in order.
    pub fn publish(&self, value: V, device_id: &DeviceId) {
        let mut state = locked(&self.state);
        if state.latest.get(device_id) == Some(&value) {
            return;
        }
        state.latest.insert(device_id.clone(), value.clone());
        for subscriber in state.subscribers.values().filter(|subscriber| subscriber.device_id == *device_id) {
            subscriber.sender.send(value.clone());
        }
    }

    /// The device's latest state (when there is one), then each change, keeping only the newest one
    /// a slow reader has not taken yet. Dropping the stream unsubscribes.
    pub fn changes(&self, device_id: &DeviceId) -> EventStream<V> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let id = {
            let mut state = locked(&self.state);
            state.next_id += 1;
            let id = state.next_id;
            if let Some(latest) = state.latest.get(device_id) {
                sender.send(latest.clone());
            }
            state.subscribers.insert(id, Subscriber { device_id: device_id.clone(), sender: sender.clone() });
            id
        };
        let state = Arc::downgrade(&self.state);
        sender.on_termination(move |_| {
            if let Some(state) = state.upgrade() {
                let removed = locked(&state).subscribers.remove(&id);
                drop(removed);
            }
        });
        stream
    }

    pub fn subscriber_count(&self) -> usize {
        locked(&self.state).subscribers.len()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use trail_base::DeviceNamespace;

    fn device(name: &str) -> DeviceId {
        DeviceId::new(DeviceNamespace::AndroidEmulator, name).unwrap()
    }

    #[test]
    fn retiring_an_identity_drops_only_its_replay() {
        let board = DaemonDeviceStateBoard::new();
        board.publish(1, &device("A"));
        board.publish(2, &device("B"));
        board.forget(&device("A"));
        assert_eq!(board.latest(&device("A")), None);
        assert_eq!(board.changes(&device("A")).try_next(), None);
        assert_eq!(board.latest(&device("B")), Some(2));
    }

    #[tokio::test]
    async fn a_subscriber_gets_the_latest_state_then_its_devices_changes() {
        let board = DaemonDeviceStateBoard::new();
        board.publish(1, &device("A"));
        let mut changes = board.changes(&device("A"));
        assert_eq!(changes.next().await, Some(1));
        board.publish(9, &device("B"));
        board.publish(1, &device("A"));
        assert_eq!(changes.try_next(), None, "neither another device nor an equal state is a change");
        board.publish(2, &device("A"));
        board.publish(3, &device("A"));
        assert_eq!(changes.next().await, Some(3), "a slow reader gets the newest state only");
        assert_eq!(board.latest(&device("A")), Some(3));
        assert_eq!(board.latest(&device("C")), None);
        drop(changes);
        assert_eq!(board.subscriber_count(), 0);
    }
}
