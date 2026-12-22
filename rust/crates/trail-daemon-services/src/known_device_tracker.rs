//! Keeps the list of remembered physical devices in step with what discovery sees.

use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::SystemTime;

use futures_util::future::BoxFuture;
use trail_base::{DeviceId, TrailResult};
use trail_device::{
    DeviceDiscoverySnapshot, DevicePresence, KnownDevice, KnownDeviceMerge, KnownDeviceMergeInput,
    KnownDeviceStore, SafeDiagnostic,
};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Daemon, "known-devices");

pub type DiscoverDevices = Arc<dyn Fn() -> BoxFuture<'static, DeviceDiscoverySnapshot> + Send + Sync>;
pub type ExplainDisconnection = Arc<dyn Fn(&DeviceId) -> Option<SafeDiagnostic> + Send + Sync>;
pub type DeferredNetworkDevices = Arc<dyn Fn() -> HashSet<DeviceId> + Send + Sync>;

#[derive(Default)]
struct State {
    known: Option<Vec<KnownDevice>>,
    previously_present: HashSet<DeviceId>,
    /// A change the store refused: written again with the next discovery.
    unsaved: bool,
}

/// Turns what discovery sees now into what the catalog lists: the present devices plus the physical
/// ones Trail remembers ([`KnownDeviceMerge`]), keeping the stored file in step.
///
/// It holds the one thing the pure merge cannot know: which physical devices the previous merge
/// found connected, so a device that just left gets its `lastSeen` stamped.
pub struct KnownDeviceTracker {
    discover: DiscoverDevices,
    store: Arc<dyn KnownDeviceStore>,
    /// Why a remembered physical device is gone, from the adapters' own evidence.
    explain_disconnection: ExplainDisconnection,
    /// Remembered physical devices passively heard on Wi-Fi while another Trail holds them.
    deferred_network_devices: DeferredNetworkDevices,
    now: Arc<dyn Fn() -> SystemTime + Send + Sync>,
    state: Mutex<State>,
    /// Saves run one at a time, each writing the `known` current when it starts: whichever save runs
    /// last always carries the latest state, so none can regress an earlier one.
    saving: tokio::sync::Mutex<()>,
}

impl KnownDeviceTracker {
    pub fn new(discover: DiscoverDevices, store: Arc<dyn KnownDeviceStore>) -> Self {
        Self {
            discover,
            store,
            explain_disconnection: Arc::new(|_| None),
            deferred_network_devices: Arc::new(HashSet::new),
            now: Arc::new(SystemTime::now),
            state: Mutex::new(State::default()),
            saving: tokio::sync::Mutex::new(()),
        }
    }

    #[must_use]
    pub fn explaining_disconnection(mut self, explain: ExplainDisconnection) -> Self {
        self.explain_disconnection = explain;
        self
    }

    #[must_use]
    pub fn deferring_network_devices(mut self, deferred: DeferredNetworkDevices) -> Self {
        self.deferred_network_devices = deferred;
        self
    }

    #[must_use]
    pub fn with_now(mut self, now: Arc<dyn Fn() -> SystemTime + Send + Sync>) -> Self {
        self.now = now;
        self
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub async fn snapshot(&self) -> DeviceDiscoverySnapshot {
        let present = (self.discover)().await;
        let stored = self.loaded_known().await;
        // One lock from reading the state to writing it back: two discoveries that overlap each
        // merge against the other's result, never a stale copy.
        let (snapshot, save) = {
            let mut state = self.state();
            let explanations: HashMap<DeviceId, SafeDiagnostic> = stored
                .iter()
                .filter_map(|record| {
                    (self.explain_disconnection)(&record.device_id)
                        .map(|explanation| (record.device_id.clone(), explanation))
                })
                .collect();
            // What another discovery or `forget` left while this one loaded is what merges.
            let known = state.known.clone().unwrap_or(stored);
            let now = crate::dates::unix_seconds((self.now)());
            let mut input = KnownDeviceMergeInput::new(present, known, (now * 1000.0) as i64);
            input.previously_present = state.previously_present.clone();
            input.disconnection_explanations = explanations;
            input.deferred_network_devices = (self.deferred_network_devices)();
            let merged = KnownDeviceMerge::merge(input);
            state.known = Some(merged.known);
            state.previously_present = merged
                .snapshot
                .devices
                .iter()
                .filter(|device| device.presence == Some(DevicePresence::Connected))
                .map(|device| device.device_id.clone())
                .collect();
            (merged.snapshot, merged.changed || state.unsaved)
        };
        if save {
            self.persist().await;
        }
        snapshot
    }

    /// Whether Trail remembers `device_id`.
    pub async fn is_known(&self, device_id: &DeviceId) -> bool {
        self.loaded_known().await.iter().any(|record| record.device_id == *device_id)
    }

    /// Drops the record. A device that is still connected is recorded again by the next discovery.
    pub async fn forget(&self, device_id: &DeviceId) -> TrailResult<bool> {
        let loaded = self.loaded_known().await;
        let Some(removed) = loaded.iter().find(|record| record.device_id == *device_id).cloned() else {
            return Ok(false);
        };
        // Memory first, with no suspension before it: a discovery or save that runs while this one
        // is suspended in the store must already see the device as forgotten.
        {
            let mut state = self.state();
            let mut known = state.known.take().unwrap_or(loaded);
            known.retain(|record| record.device_id != *device_id);
            state.known = Some(known);
            state.previously_present.remove(device_id);
        }
        match self.write().await {
            Ok(()) => {
                self.state().unsaved = false;
                Ok(true)
            }
            Err(error) => {
                // The store refused, so the device is still remembered on disk: keep it
                // remembered.
                let mut state = self.state();
                if let Some(known) = state.known.as_mut()
                    && !known.iter().any(|record| record.device_id == *device_id)
                {
                    known.push(removed);
                }
                // A concurrent save may have written the list without the device meanwhile.
                state.unsaved = true;
                Err(error)
            }
        }
    }

    async fn loaded_known(&self) -> Vec<KnownDevice> {
        if let Some(known) = self.state().known.clone() {
            return known;
        }
        let loaded = self.store.load().await;
        // A concurrent call may have loaded while this one waited.
        self.state().known.get_or_insert(loaded).clone()
    }

    async fn persist(&self) {
        match self.write().await {
            Ok(()) => self.state().unsaved = false,
            Err(error) => {
                self.state().unsaved = true;
                LOG.warning(
                    "Known devices could not be saved; will retry with the next discovery",
                    &[("reason", LogValue::error(&error))],
                );
            }
        }
    }

    /// Saves the current `known`, after every save already in flight or waiting.
    async fn write(&self) -> TrailResult<()> {
        let _turn = self.saving.lock().await;
        let known = self.state().known.clone().unwrap_or_default();
        self.store.save(known).await
    }
}
