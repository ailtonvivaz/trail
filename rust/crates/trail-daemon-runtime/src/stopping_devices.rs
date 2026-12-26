//! The devices this daemon is stopping right now.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, PoisonError};

use trail_base::{ChangeSignal, DeviceId, EventStream, OnDrop};

/// So the catalog can say `stopping` instead of `starting` while the platform reports the device as
/// transitioning.
///
/// A count per device: overlapping stops of the same device keep it `stopping` until the last one
/// ends, instead of the first end clearing the state under the others.
#[derive(Clone, Default)]
pub struct StoppingDevices {
    counts: Arc<Mutex<HashMap<DeviceId, usize>>>,
    signal: ChangeSignal<()>,
}

impl StoppingDevices {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn ids(&self) -> HashSet<DeviceId> {
        self.counts.lock().unwrap_or_else(PoisonError::into_inner).keys().cloned().collect()
    }

    pub fn changes(&self) -> EventStream<()> {
        self.signal.changes(None)
    }

    /// Marks `device_id` as stopping until the returned guard is dropped.
    #[must_use]
    pub fn begin(&self, device_id: &DeviceId) -> OnDrop<impl FnOnce() + use<>> {
        *self.counts.lock().unwrap_or_else(PoisonError::into_inner).entry(device_id.clone()).or_default() += 1;
        self.signal.notify_all();
        let (this, device_id) = (self.clone(), device_id.clone());
        OnDrop::new(move || this.end(&device_id))
    }

    fn end(&self, device_id: &DeviceId) {
        {
            let mut counts = self.counts.lock().unwrap_or_else(PoisonError::into_inner);
            if let Some(count) = counts.get_mut(device_id) {
                *count -= 1;
                if *count == 0 {
                    counts.remove(device_id);
                }
            }
        }
        self.signal.notify_all();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use trail_base::DeviceNamespace;

    #[tokio::test]
    async fn overlapping_stops_keep_the_device_stopping_until_the_last_ends() {
        let stopping = StoppingDevices::new();
        let device = DeviceId::new(DeviceNamespace::AndroidEmulator, "Pixel").unwrap();
        let mut changes = stopping.changes();
        let first = stopping.begin(&device);
        let second = stopping.begin(&device);
        assert_eq!(changes.next().await, Some(()));
        drop(first);
        assert!(stopping.ids().contains(&device));
        drop(second);
        assert!(stopping.ids().is_empty());
        assert_eq!(changes.next().await, Some(()));
    }
}
