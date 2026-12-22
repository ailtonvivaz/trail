//! The device model of Trail: what a device is and how it is named and selected, whether the host
//! can use each platform, the fold, lock, rotation and restoration of a device, the physical devices
//! Trail remembers and the setup of a platform. Nothing here opens a Session.

#![forbid(unsafe_code)]

#[macro_use]
mod macros;
mod dates;
mod device;
mod platform_setup;
mod session;
#[cfg(any(test, feature = "testing"))]
pub mod testing;
#[cfg(test)]
mod tests;

use std::sync::{Mutex, MutexGuard, PoisonError};

use trail_base::EventSender;
use unicode_normalization::UnicodeNormalization;

pub use device::*;
pub use platform_setup::*;
pub use session::*;
pub use trail_base::{DeviceEnvironment, DeviceId, DeviceNamespace, DevicePlatform};

pub(crate) fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every critical section here leaves the state whole, so a panic elsewhere cannot corrupt it.
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// A name as names compare: by Unicode canonical equivalence.
pub(crate) fn canonical_name(name: &str) -> impl Iterator<Item = char> + '_ {
    name.nfc()
}

/// Subscribers of a value that changes; each keeps only the newest.
pub(crate) struct ValueSubscribers<T> {
    senders: Vec<EventSender<T>>,
}

impl<T> Default for ValueSubscribers<T> {
    fn default() -> Self {
        Self {
            senders: Vec::new(),
        }
    }
}

impl<T: Clone> ValueSubscribers<T> {
    pub(crate) fn add(&mut self, sender: EventSender<T>) {
        self.senders.retain(|sender| !sender.is_terminated());
        self.senders.push(sender);
    }

    pub(crate) fn send(&mut self, value: T) {
        self.senders.retain(|sender| !sender.is_terminated());
        for sender in &self.senders {
            sender.send(value.clone());
        }
    }
}
