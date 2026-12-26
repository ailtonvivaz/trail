//! The iOS devices as the provider last listed them.

use std::collections::{BTreeMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use trail_api as api;
use trail_base::{ChangeSignal, DeviceId, EventStream, OwnedTask, TrailError, TrailErrorCode, TrailResult};
use trail_client::observations::{TrailObservationTopic, TrailObserved};
use trail_client::wire::ForwardedRequest;
use trail_device::DeviceDescriptor;
use trail_logging::{Area, LogValue, Logger};

use crate::merge::{descriptor, ios_devices};
use crate::{IosProvider, IosProviderCall};

static LOG: Logger = Logger::new(Area::Daemon, "ios-provider");

#[derive(Default)]
struct State {
    latest: Option<Arc<api::DeviceListResponse>>,
    /// Counts the lists the provider pushed: one of them is newer than a list asked for before it.
    pushed: u64,
    follow: Option<OwnedTask<()>>,
}

/// Kept current by the provider's own `devices` topic from the first time it is asked for, so
/// choosing a device costs no round trip.
pub struct IosInventory {
    provider: Arc<IosProvider>,
    state: Arc<Mutex<State>>,
    changes: ChangeSignal<()>,
}

fn locked(state: &Mutex<State>) -> MutexGuard<'_, State> {
    state.lock().unwrap_or_else(PoisonError::into_inner)
}

impl IosInventory {
    pub fn new(provider: Arc<IosProvider>) -> Self {
        Self { provider, state: Arc::default(), changes: ChangeSignal::new() }
    }

    pub fn provider(&self) -> &Arc<IosProvider> {
        &self.provider
    }

    /// The iOS devices as last listed; `None` before the first list.
    pub fn latest(&self) -> Option<Arc<api::DeviceListResponse>> {
        locked(&self.state).latest.clone()
    }

    /// A signal each time the provider lists something else.
    pub fn changes(&self) -> EventStream<()> {
        self.changes.changes(None)
    }

    /// Follows the provider's devices until this value goes; starts the provider.
    pub fn follow(&self) {
        let mut state = locked(&self.state);
        if state.follow.is_some() {
            return;
        }
        let mut devices = self.provider.observe::<Box<serde_json::value::RawValue>>(TrailObservationTopic::raw(
            "devices",
            None,
            BTreeMap::new(),
        ));
        let (shared, changes) = (Arc::downgrade(&self.state), self.changes.clone());
        state.follow = Some(OwnedTask::spawn(async move {
            while let Some(observed) = devices.next().await {
                let value = match observed {
                    Ok(TrailObserved::Value { value, .. }) => value,
                    Ok(_) => continue,
                    Err(error) => {
                        LOG.warning("The iOS devices are no longer followed", &[("error", LogValue::error(&error))]);
                        break;
                    }
                };
                let list = match serde_json::from_str(value.get()) {
                    Ok(list) => Arc::new(ios_devices(list)),
                    Err(error) => {
                        LOG.warning("The provider's devices could not be read", &[("cause", LogValue::private(error))]);
                        continue;
                    }
                };
                let Some(state) = shared.upgrade() else { return };
                {
                    let mut state = locked(&state);
                    state.pushed += 1;
                    state.latest = Some(list);
                }
                changes.notify(&());
            }
            // The next question follows again.
            if let Some(state) = shared.upgrade() {
                locked(&state).follow = None;
            }
        }));
    }

    /// Discovers now and returns what the provider listed.
    pub async fn refresh(&self, call: &IosProviderCall) -> TrailResult<Arc<api::DeviceListResponse>> {
        self.follow();
        let before = locked(&self.state).pushed;
        let request = ForwardedRequest {
            operation: "listDevices",
            method: "GET",
            path: "/v0/devices".to_owned(),
            query: Vec::new(),
            body: None,
        };
        let answer = self.provider.forward(request, call).await?;
        let list = if answer.status == 200 { serde_json::from_slice(&answer.body).ok() } else { None };
        let Some(list) = list else {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The iOS provider did not list its devices.",
            )
            .retryable(true)
            .detail("status", answer.status.to_string()));
        };
        let list = Arc::new(ios_devices(list));
        let mut state = locked(&self.state);
        if state.pushed == before {
            state.latest = Some(list.clone());
        }
        Ok(list)
    }

    /// `list` as the daemon chooses among devices. A device this build cannot read is left out.
    pub fn descriptors(list: &api::DeviceListResponse) -> Vec<DeviceDescriptor> {
        list.devices.iter().filter_map(readable).collect()
    }

    /// The physical devices of `list` somebody asked the provider to use.
    pub fn in_use(list: &api::DeviceListResponse) -> HashSet<DeviceId> {
        let asked = |device: &&api::DeviceDescriptor| device.usage.as_ref().is_some_and(|usage| usage.requested);
        list.devices.iter().filter(asked).filter_map(readable).map(|device| device.device_id).collect()
    }
}

fn readable(device: &api::DeviceDescriptor) -> Option<DeviceDescriptor> {
    match descriptor(device) {
        Ok(descriptor) => Some(descriptor),
        Err(error) => {
            LOG.warning("An iOS device was left out", &[("error", LogValue::error(&error))]);
            None
        }
    }
}
