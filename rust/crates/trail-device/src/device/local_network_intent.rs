//! Whether the user asked for something that needs the system's Local Network permission.

use std::sync::Mutex;

use trail_base::{Buffering, EventStream, event_stream};

use crate::ValueSubscribers;

/// The single gate every code path that touches the Local Network asks first: the iOS Bonjour
/// browse, the Android Bonjour browse and the adb server's mDNS (a system permission is never asked
/// by Trail on its own).
///
/// Only an explicit user gesture grants it (`grant()`): "Use over Wi-Fi", pairing, connecting by
/// address, turning on Wi-Fi when plugged. The daemon persists it and feeds it back at startup
/// (`restore`), so a user who already opted in is not asked again to switch it on. Remote access is
/// not covered here: it only listens while the user turned it on.
///
/// Sticky on purpose: the system keeps the permission per app, so there is nothing to give back.
pub struct LocalNetworkIntent {
    state: Mutex<State>,
}

struct State {
    is_granted: bool,
    subscribers: ValueSubscribers<bool>,
}

impl Default for LocalNetworkIntent {
    fn default() -> Self {
        Self::new(false)
    }
}

impl LocalNetworkIntent {
    pub fn new(is_granted: bool) -> Self {
        Self { state: Mutex::new(State { is_granted, subscribers: ValueSubscribers::default() }) }
    }

    pub fn is_granted(&self) -> bool {
        crate::locked(&self.state).is_granted
    }

    /// The user's gesture that needs Local Network. Idempotent; subscribers hear only the first.
    pub fn grant(&self) {
        self.set(true);
    }

    /// The persisted value at startup. Not a gesture: it only restores what a past gesture granted.
    pub fn restore(&self, is_granted: bool) {
        if is_granted {
            self.set(true);
        }
    }

    fn set(&self, value: bool) {
        let mut state = crate::locked(&self.state);
        if state.is_granted == value {
            return;
        }
        state.is_granted = value;
        state.subscribers.send(value);
    }

    /// Returns at once when granted, else when `grant()` runs. Dropping the future stops waiting.
    pub async fn wait_until_granted(&self) {
        let mut stream = {
            let (sender, stream) = event_stream(Buffering::Newest(1));
            let mut state = crate::locked(&self.state);
            if state.is_granted {
                return;
            }
            state.subscribers.add(sender);
            stream
        };
        while let Some(granted) = stream.next().await {
            if granted {
                return;
            }
        }
    }

    /// The values from now on (latest-only; not the current one), for persisting.
    pub fn changes(&self) -> EventStream<bool> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        crate::locked(&self.state).subscribers.add(sender);
        stream
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    #[tokio::test]
    async fn subscribers_hear_only_the_first_grant_and_a_waiter_wakes_on_the_gesture() {
        let intent = Arc::new(LocalNetworkIntent::new(false));
        let mut changes = intent.changes();
        let waiting = intent.clone();
        let waiter = tokio::spawn(async move { waiting.wait_until_granted().await });

        intent.restore(false);
        assert!(!intent.is_granted());
        intent.grant();
        intent.grant();

        assert_eq!(changes.next().await, Some(true));
        assert_eq!(changes.try_next(), None);
        waiter.await.unwrap();
        // Granted: returns at once.
        LocalNetworkIntent::new(true).wait_until_granted().await;
    }
}
