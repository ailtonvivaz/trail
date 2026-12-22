//! Process-resident discovery catalog. Known selectors stay on the hot path; an explicit device
//! listing, a miss, or invalidation is the reconciliation boundary.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use futures_util::FutureExt;
use futures_util::future::{BoxFuture, Shared};
use trail_base::{DeviceId, DevicePlatform, TrailError, TrailErrorCode, TrailResult, run_to_completion};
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

/// The devices of a platform another process of this daemon drives. The catalog only chooses among
/// them: they are not part of its snapshots.
#[async_trait]
pub trait ForeignDeviceInventory: Send + Sync {
    fn platform(&self) -> DevicePlatform;

    /// The devices as last listed; `None` before the first list.
    fn current(&self) -> Option<Vec<DeviceDescriptor>>;

    /// Lists them now; empty when they cannot be listed.
    async fn refresh(&self) -> Vec<DeviceDescriptor>;
}

/// Where the device a selector names can be, so a canonical id never waits for the other side.
#[derive(Clone, Copy)]
struct Reach<'a> {
    own: bool,
    foreign: Option<&'a dyn ForeignDeviceInventory>,
}

fn lock(state: &Mutex<State>) -> MutexGuard<'_, State> {
    state.lock().unwrap_or_else(PoisonError::into_inner)
}

pub struct DeviceCatalog {
    discover: DiscoverDevices,
    references: DeviceReferenceCatalog,
    foreign: Option<Arc<dyn ForeignDeviceInventory>>,
    state: Arc<Mutex<State>>,
}

impl DeviceCatalog {
    pub const AUTOMATIC_SELECTOR: &'static str = "@started";

    pub fn new(discover: DiscoverDevices) -> Self {
        Self::with_references(discover, DeviceReferenceCatalog::default())
    }

    pub fn with_references(discover: DiscoverDevices, references: DeviceReferenceCatalog) -> Self {
        Self { discover, references, foreign: None, state: Arc::default() }
    }

    /// Selectors also choose among the devices of `foreign`.
    #[must_use]
    pub fn choosing_among(mut self, foreign: Option<Arc<dyn ForeignDeviceInventory>>) -> Self {
        self.foreign = foreign;
        self
    }

    pub async fn snapshot(&self, force_refresh: bool) -> DeviceDiscoverySnapshot {
        let refresh = {
            let mut state = lock(&self.state);
            if !force_refresh && let Some(entry) = &state.entry {
                return entry.clone();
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
        let reach = self.reach(selector);
        if let Some(known) = self.known(reach) {
            return match self.resolve_in(selector, scope, &known) {
                // Reconcile only on a miss. Known devices never pay for discovery.
                Err(error)
                    if matches!(error.code, TrailErrorCode::DeviceNotFound | TrailErrorCode::DeviceAmbiguous) =>
                {
                    let fresh = self.discovered(reach, true).await;
                    self.resolve_in(selector, scope, &fresh)
                }
                resolved => resolved,
            };
        }
        let fresh = self.discovered(reach, false).await;
        self.resolve_in(selector, scope, &fresh)
    }

    fn reach(&self, selector: &str) -> Reach<'_> {
        let Some(foreign) = self.foreign.as_deref() else { return Reach { own: true, foreign: None } };
        let bound = lock(&self.state).bindings.get(selector).cloned();
        match bound.or_else(|| DeviceId::parse(selector).ok()) {
            Some(device_id) if device_id.namespace().platform() == foreign.platform() => {
                Reach { own: false, foreign: Some(foreign) }
            }
            Some(_) => Reach { own: true, foreign: None },
            None => Reach { own: true, foreign: Some(foreign) },
        }
    }

    /// The devices within `reach`, when every side of it has been listed.
    fn known(&self, reach: Reach) -> Option<Vec<DeviceDescriptor>> {
        let mut devices = if reach.own { lock(&self.state).entry.as_ref()?.devices.clone() } else { Vec::new() };
        if let Some(foreign) = reach.foreign {
            devices.extend(foreign.current()?);
        }
        Some(devices)
    }

    async fn discovered(&self, reach: Reach<'_>, force_refresh: bool) -> Vec<DeviceDescriptor> {
        let own = async { if reach.own { self.snapshot(force_refresh).await.devices } else { Vec::new() } };
        let foreign = async {
            let Some(foreign) = reach.foreign else { return Vec::new() };
            match foreign.current() {
                Some(devices) if !force_refresh => devices,
                _ => foreign.refresh().await,
            }
        };
        let (mut devices, foreign) = tokio::join!(own, foreign);
        devices.extend(foreign);
        devices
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
        devices: &[DeviceDescriptor],
    ) -> TrailResult<DeviceDescriptor> {
        if let Some(session_default) = Self::session_default(selector)? {
            let bound = lock(&self.state).bindings.get(selector).cloned();
            if let Some(bound) = bound {
                let Some(device) = devices.iter().find(|device| device.device_id == bound) else {
                    return Err(TrailError::new(
                        TrailErrorCode::DeviceNotFound,
                        "The device for this session is unavailable. Reconnect it or specify another device.",
                    )
                    .detail("deviceId", bound.as_str()));
                };
                return self.references.resolve(bound.as_str(), std::slice::from_ref(device), scope).cloned();
            }
            let device = self.resolve_in(session_default, scope, devices)?;
            lock(&self.state).bindings.insert(selector.to_owned(), device.device_id.clone());
            return Ok(device);
        }
        if selector == Self::AUTOMATIC_SELECTOR {
            let started: Vec<&DeviceDescriptor> =
                devices.iter().filter(|device| device.observed_state == DeviceObservedState::Started).collect();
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
        self.references.resolve(selector, devices, scope).cloned()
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
