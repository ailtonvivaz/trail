use std::collections::{BTreeSet, HashSet};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use trail_base::{DeviceId, EventStream, TrailResult};
use trail_device::{
    DeviceHolder, DeviceOwnership, DeviceOwnershipRegistry, DeviceReleasePhase, OwnedDeviceSet, ReleaseRequestHandler,
};

#[derive(Default)]
struct State {
    foreign: HashSet<DeviceId>,
    release: Option<ReleaseRequestHandler>,
}

/// Keeps what the Runtime owns, with no other Trail but the one a test plays.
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
    /// Another Trail asks for the device, once; like a release request, it reserves the device for
    /// that Trail until `withdraw`.
    pub async fn ask(&self, device_id: &DeviceId) {
        let release = {
            let mut state = self.state.lock().unwrap();
            state.foreign.insert(device_id.clone());
            state.release.clone()
        };
        if let Some(release) = release {
            release(device_id.clone(), other()).await;
        }
    }

    /// The asking Trail gave up (its wait ended, or the request expired).
    pub fn withdraw(&self, device_id: &DeviceId) {
        self.state.lock().unwrap().foreign.remove(device_id);
    }
}

struct RecordedOwnership {
    on_release: Mutex<Option<Box<dyn FnOnce() + Send>>>,
}

impl DeviceOwnership for RecordedOwnership {
    fn release(&self) {
        let action = self.on_release.lock().unwrap().take();
        if let Some(action) = action {
            action();
        }
    }
}

#[async_trait]
impl DeviceOwnershipRegistry for RecordingOwnershipRegistry {
    fn acquire(&self, device_id: &DeviceId) -> TrailResult<Box<dyn DeviceOwnership>> {
        if self.state.lock().unwrap().foreign.contains(device_id) {
            return Err(other().in_use_error(device_id, None));
        }
        self.owned.insert(device_id.clone());
        let (owned, device_id) = (self.owned.clone(), device_id.clone());
        Ok(Box::new(RecordedOwnership { on_release: Mutex::new(Some(Box::new(move || owned.remove(&device_id)))) }))
    }

    fn owned_devices(&self) -> EventStream<BTreeSet<DeviceId>> {
        self.owned.observe()
    }

    fn foreign_holder(&self, device_id: &DeviceId) -> Option<DeviceHolder> {
        self.state.lock().unwrap().foreign.contains(device_id).then(other)
    }

    /// The other Trail lets go at once when asked.
    async fn request_release(&self, device_id: &DeviceId, _: u64) -> TrailResult<Option<DeviceHolder>> {
        Ok(self.state.lock().unwrap().foreign.remove(device_id).then(other))
    }

    fn watch_release_requests(&self, release: ReleaseRequestHandler) {
        self.state.lock().unwrap().release = Some(Arc::clone(&release));
    }

    fn report_release_phase(&self, _: &DeviceId, _: DeviceReleasePhase) {}

    fn stop_watching(&self) {
        self.state.lock().unwrap().release = None;
    }
}
