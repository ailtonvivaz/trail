//! Records what the Runtime does with device ownership, with no other Trail but the one a test
//! plays.

use std::collections::{BTreeSet, HashSet};
use std::sync::{Arc, Mutex, MutexGuard};

use async_trait::async_trait;
use trail_base::{DeviceId, EventStream, TrailResult};
use trail_device::{
    DeviceHolder, DeviceOwnership, DeviceOwnershipRegistry, DeviceReleasePhase, OwnedDeviceSet, ReleaseRequestHandler,
};

#[derive(Default)]
struct State {
    foreign: HashSet<DeviceId>,
    phases: Vec<DeviceReleasePhase>,
    requests: Vec<DeviceId>,
    release: Option<ReleaseRequestHandler>,
}

#[derive(Default)]
pub struct RecordingOwnershipRegistry {
    owned: OwnedDeviceSet,
    state: Mutex<State>,
}

fn other() -> DeviceHolder {
    DeviceHolder {
        process_id: 4242,
        data_home: "/homes/other".to_owned(),
        executable: None,
        build_identity: None,
        since_milliseconds: 0,
    }
}

impl RecordingOwnershipRegistry {
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap()
    }

    pub fn owns(&self, device_id: &DeviceId) -> bool {
        self.owned.current().contains(device_id)
    }

    pub fn reported_phases(&self) -> Vec<DeviceReleasePhase> {
        self.state().phases.clone()
    }

    pub fn set_foreign_holder(&self, device_id: &DeviceId) {
        self.state().foreign.insert(device_id.clone());
    }

    /// Another Trail asks for the device, once; like a release request, it reserves the device for
    /// that Trail until `withdraw`.
    pub async fn ask(&self, device_id: &DeviceId) {
        let release = {
            let mut state = self.state();
            state.foreign.insert(device_id.clone());
            state.release.clone()
        };
        if let Some(release) = release {
            release(device_id.clone(), other()).await;
        }
    }

    /// The asking Trail gave up (its wait ended, or the request expired).
    pub fn withdraw(&self, device_id: &DeviceId) {
        self.state().foreign.remove(device_id);
    }

    pub fn release_requests(&self) -> Vec<DeviceId> {
        self.state().requests.clone()
    }
}

#[async_trait]
impl DeviceOwnershipRegistry for RecordingOwnershipRegistry {
    fn acquire(&self, device_id: &DeviceId) -> TrailResult<Box<dyn DeviceOwnership>> {
        if self.state().foreign.contains(device_id) {
            return Err(other().in_use_error(device_id, None));
        }
        self.owned.insert(device_id.clone());
        Ok(Box::new(RecordedOwnership { owned: self.owned.clone(), device_id: Mutex::new(Some(device_id.clone())) }))
    }

    fn owned_devices(&self) -> EventStream<BTreeSet<DeviceId>> {
        self.owned.observe()
    }

    fn foreign_holder(&self, device_id: &DeviceId) -> Option<DeviceHolder> {
        self.state().foreign.contains(device_id).then(other)
    }

    /// The other Trail lets go at once when asked.
    async fn request_release(&self, device_id: &DeviceId, _: u64) -> TrailResult<Option<DeviceHolder>> {
        let mut state = self.state();
        state.requests.push(device_id.clone());
        Ok(state.foreign.remove(device_id).then(other))
    }

    fn watch_release_requests(&self, release: ReleaseRequestHandler) {
        self.state().release = Some(release);
    }

    fn report_release_phase(&self, _: &DeviceId, phase: DeviceReleasePhase) {
        self.state().phases.push(phase);
    }

    fn stop_watching(&self) {
        self.state().release = None;
    }
}

struct RecordedOwnership {
    owned: OwnedDeviceSet,
    /// Taken by the first release.
    device_id: Mutex<Option<DeviceId>>,
}

impl DeviceOwnership for RecordedOwnership {
    fn release(&self) {
        if let Some(device_id) = self.device_id.lock().unwrap().take() {
            self.owned.remove(&device_id);
        }
    }
}
