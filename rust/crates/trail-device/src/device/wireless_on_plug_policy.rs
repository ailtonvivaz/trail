//! Whether plugging a physical device turns its Wi-Fi on through the cable.

use std::collections::HashSet;
use std::sync::Mutex;

use trail_base::{Buffering, ChangeSignal, DeviceId, EventSender, EventStream, event_stream};

use crate::ValueSubscribers;

/// Whether plugging a physical device turns its Wi-Fi on through the cable
/// (`turnOnWirelessWhenPlugged`, a daemon setting, off by default). One instance is shared by the
/// iOS and the Android adapter: the daemon sets it, the adapters read it on each plug and re-apply
/// when it turns on.
///
/// A daemon changes only a device it uses (a daemon never changes a device it does not own): the
/// policy also carries the set of devices with a use request in this daemon (`set_owned`; a short
/// command's ownership does not count), empty until the daemon feeds it, so the default is to change
/// nothing. A plug of a device not owned is not marked handled; the adapters hear
/// `ownership_changes()` and apply it once when the device becomes owned.
pub struct WirelessOnPlugPolicy {
    state: Mutex<State>,
    ownership: ChangeSignal<()>,
}

struct State {
    is_enabled: bool,
    owned: HashSet<DeviceId>,
    subscribers: ValueSubscribers<bool>,
}

impl Default for WirelessOnPlugPolicy {
    fn default() -> Self {
        Self::new(false)
    }
}

impl WirelessOnPlugPolicy {
    pub fn new(is_enabled: bool) -> Self {
        Self {
            state: Mutex::new(State { is_enabled, owned: HashSet::new(), subscribers: ValueSubscribers::default() }),
            ownership: ChangeSignal::new(),
        }
    }

    pub fn is_enabled(&self) -> bool {
        crate::locked(&self.state).is_enabled
    }

    /// Whether this daemon owns `device_id` now, so it may change it.
    pub fn may_change(&self, device_id: &DeviceId) -> bool {
        crate::locked(&self.state).owned.contains(device_id)
    }

    /// The devices this daemon owns now (from the ownership registry); subscribers of
    /// `ownership_changes()` hear it only when the set changed.
    pub fn set_owned(&self, owned: HashSet<DeviceId>) {
        {
            let mut state = crate::locked(&self.state);
            if state.owned == owned {
                return;
            }
            state.owned = owned;
        }
        self.ownership.notify_all();
    }

    /// A signal each time the owned set changed from now on (latest-only; re-read `may_change`).
    pub fn ownership_changes(&self) -> EventStream<()> {
        self.ownership.changes(None)
    }

    /// Changes the setting; subscribers hear it only when the value changed.
    pub fn set(&self, is_enabled: bool) {
        let mut state = crate::locked(&self.state);
        if state.is_enabled == is_enabled {
            return;
        }
        state.is_enabled = is_enabled;
        state.subscribers.send(is_enabled);
    }

    /// The values the setting changes to from now on (latest-only; not the current one).
    pub fn changes(&self) -> EventStream<bool> {
        let (sender, stream): (EventSender<bool>, _) = event_stream(Buffering::Newest(1));
        crate::locked(&self.state).subscribers.add(sender);
        stream
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn subscribers_hear_the_setting_only_when_its_value_changes() {
        let policy = WirelessOnPlugPolicy::new(false);
        let mut changes = policy.changes();

        policy.set(false);
        policy.set(true);

        assert_eq!(changes.next().await, Some(true));
        assert_eq!(changes.try_next(), None);
        assert!(policy.is_enabled());
    }
}
