//! Process-resident discovery catalog. Known selectors stay on the hot path; an explicit device
//! listing, a miss, or invalidation is the reconciliation boundary.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use futures_util::future::{BoxFuture, Shared};
use futures_util::FutureExt;
use trail_base::{run_to_completion, DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    DeviceDescriptor, DeviceDiscoverySnapshot, DeviceObservedState, DeviceReferenceCatalog, DeviceSelectionScope,
};

use crate::known_device_tracker::DiscoverDevices;

type Refresh = Shared<BoxFuture<'static, DeviceDiscoverySnapshot>>;

#[derive(Default)]
struct State {
    /// A command override never writes the client's default. Discovery invalidation drops only the
    /// inventory, so a missing device cannot transfer a binding.
    bindings: HashMap<String, DeviceId>,
    entry: Option<DeviceDiscoverySnapshot>,
    /// The discovery in flight and the catalog generation it reads for.
    refresh: Option<(u64, Refresh)>,
    generation: u64,
    physical_discovery_count: u64,
}

fn lock(state: &Mutex<State>) -> MutexGuard<'_, State> {
    state.lock().unwrap_or_else(PoisonError::into_inner)
}

pub struct DeviceCatalog {
    discover: DiscoverDevices,
    references: DeviceReferenceCatalog,
    state: Arc<Mutex<State>>,
}

impl DeviceCatalog {
    pub const AUTOMATIC_SELECTOR: &'static str = "@started";

    pub fn new(discover: DiscoverDevices) -> Self {
        Self::with_references(discover, DeviceReferenceCatalog::default())
    }

    pub fn with_references(discover: DiscoverDevices, references: DeviceReferenceCatalog) -> Self {
        Self { discover, references, state: Arc::default() }
    }

    pub async fn snapshot(&self, force_refresh: bool) -> DeviceDiscoverySnapshot {
        let refresh = {
            let mut state = lock(&self.state);
            if !force_refresh {
                if let Some(entry) = &state.entry {
                    return entry.clone();
                }
            }
            match &state.refresh {
                Some((generation, refresh)) if *generation == state.generation => refresh.clone(),
                _ => {
                    let refresh = self.start_refresh(state.generation);
                    state.refresh = Some((state.generation, refresh.clone()));
                    state.physical_discovery_count = state.physical_discovery_count.wrapping_add(1);
                    refresh
                }
            }
        };
        refresh.await
    }

    fn start_refresh(&self, refresh_generation: u64) -> Refresh {
        let discover = self.discover.clone();
        let state = self.state.clone();
        run_to_completion(async move {
            let snapshot = discover().await;
            let mut state = lock(&state);
            if state.generation == refresh_generation {
                state.entry = Some(snapshot.clone());
            }
            if state.refresh.as_ref().is_some_and(|(generation, _)| *generation == refresh_generation) {
                state.refresh = None;
            }
            snapshot
        })
        .boxed()
        .shared()
    }

    pub async fn resolve(&self, selector: &str, scope: DeviceSelectionScope) -> TrailResult<DeviceDescriptor> {
        let entry = lock(&self.state).entry.clone();
        if let Some(entry) = entry {
            return match self.resolve_in(selector, scope, &entry) {
                // Reconcile only on a miss. Known devices never pay for discovery.
                Err(error)
                    if matches!(error.code, TrailErrorCode::DeviceNotFound | TrailErrorCode::DeviceAmbiguous) =>
                {
                    let fresh = self.snapshot(true).await;
                    self.resolve_in(selector, scope, &fresh)
                }
                resolved => resolved,
            };
        }
        let fresh = self.snapshot(false).await;
        self.resolve_in(selector, scope, &fresh)
    }

    /// The default device a `@session:<client>:<selector>` selector binds, `None` for any other.
    pub fn session_default(selector: &str) -> TrailResult<Option<&str>> {
        if !selector.starts_with("@session:") {
            return Ok(None);
        }
        let parts: Vec<&str> = selector.splitn(3, ':').collect();
        match parts[..] {
            [_, session, default]
                if !session.is_empty() && !default.is_empty() && !default.starts_with("@session:") =>
            {
                Ok(Some(default))
            }
            _ => Err(TrailError::new(TrailErrorCode::InvalidArgument, "Invalid session device selector.")),
        }
    }

    fn resolve_in(
        &self,
        selector: &str,
        scope: DeviceSelectionScope,
        snapshot: &DeviceDiscoverySnapshot,
    ) -> TrailResult<DeviceDescriptor> {
        if let Some(session_default) = Self::session_default(selector)? {
            let bound = lock(&self.state).bindings.get(selector).cloned();
            if let Some(bound) = bound {
                let Some(device) = snapshot.devices.iter().find(|device| device.device_id == bound) else {
                    return Err(TrailError::new(
                        TrailErrorCode::DeviceNotFound,
                        "The device for this session is unavailable. Reconnect it or specify another device.",
                    )
                    .detail("deviceId", bound.as_str()));
                };
                return self
                    .references
                    .resolve(bound.as_str(), std::slice::from_ref(device), scope)
                    .cloned();
            }
            let device = self.resolve_in(session_default, scope, snapshot)?;
            lock(&self.state).bindings.insert(selector.to_owned(), device.device_id.clone());
            return Ok(device);
        }
        if selector == Self::AUTOMATIC_SELECTOR {
            let started: Vec<&DeviceDescriptor> = snapshot
                .devices
                .iter()
                .filter(|device| device.observed_state == DeviceObservedState::Started)
                .collect();
            let Some(only) = started.first() else {
                return Err(TrailError::new(TrailErrorCode::DeviceNotFound, "No started device is available.")
                    .detail("selectionSource", "sole_started"));
            };
            if started.len() != 1 {
                return Err(TrailError::new(
                    TrailErrorCode::DeviceAmbiguous,
                    "More than one started device is available.",
                )
                .detail("selectionSource", "sole_started")
                .detail("candidateCount", started.len().to_string()));
            }
            return Ok((*only).clone());
        }
        self.references.resolve(selector, &snapshot.devices, scope).cloned()
    }

    /// Later reads discover again. A discovery already in flight is left to finish: its waiters
    /// keep its whole answer, so two concurrent starts of one device never see an empty catalog.
    pub fn invalidate(&self) {
        let mut state = lock(&self.state);
        state.generation = state.generation.wrapping_add(1);
        state.refresh = None;
        state.entry = None;
    }

    pub fn discovery_count(&self) -> u64 {
        lock(&self.state).physical_discovery_count
    }
}
