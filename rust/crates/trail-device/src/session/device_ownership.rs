//! Which Trail on this host drives a device.
//!
//! Every daemon on a host sees the same Simulators and Emulators, but a device carries one Runner at
//! a time: two daemons on one device stop each other's Runner and both end up reconnecting forever. A
//! daemon therefore owns a device for as long as it has a Session on it, and another daemon never
//! takes it away unless the user asks (`request_release`).

use std::collections::{BTreeSet, HashMap};
use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use trail_base::this_host;

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use trail_base::{
    Buffering, DeviceId, EventSender, EventStream, OwnedTask, TrailError, TrailErrorCode, TrailResult, event_stream,
};

/// What runs when another Trail asks this daemon to release a device.
pub type ReleaseRequestHandler =
    Arc<dyn Fn(DeviceId, DeviceHolder) -> Pin<Box<dyn Future<Output = ()> + Send>> + Send + Sync>;

#[async_trait]
pub trait DeviceOwnershipRegistry: Send + Sync {
    /// Owns `device_id` for this daemon. Fails `device_in_use`, naming the holder, when another Trail
    /// owns it or the user asked for it to be handed to another Trail.
    fn acquire(&self, device_id: &DeviceId) -> TrailResult<Box<dyn DeviceOwnership>>;

    /// The devices this daemon owns now, then again after every change. What this daemon watches on
    /// its own (crash capture) follows it: seeing a device started is not owning it.
    fn owned_devices(&self) -> EventStream<BTreeSet<DeviceId>>;

    /// Who owns the device now, when it is another Trail; `None` when it is free or this daemon's.
    fn foreign_holder(&self, device_id: &DeviceId) -> Option<DeviceHolder>;

    /// Yields once now, then whenever who holds a device may have changed, other Trails included
    /// (`foreign_holder` answers what it is now). A change signal, not the new value: a signal that
    /// changed nothing is allowed, so a reader re-reads and compares. The default follows only this
    /// daemon's own set (`owned_devices`), right for a registry with no other Trail to meet.
    fn holder_changes(&self) -> EventStream<()> {
        let mut owned = self.owned_devices();
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let relayed = sender.clone();
        let relay = OwnedTask::spawn(async move {
            while owned.next().await.is_some() {
                relayed.send(());
            }
            relayed.finish();
        });
        sender.on_termination(move |_| drop(relay));
        stream
    }

    /// Asks the Trail that owns `device_id` to let it go, and returns once it did, keeping the device
    /// for this daemon's next Session. Returns the previous holder, `None` when the device was free.
    /// Fails `timeout` with a `reason` detail: `holder_unresponsive` when the holder never answered
    /// the request, `holder_still_releasing` when it answered but still holds the device at the
    /// deadline.
    async fn request_release(
        &self,
        device_id: &DeviceId,
        timeout_nanoseconds: u64,
    ) -> TrailResult<Option<DeviceHolder>>;

    /// Starts watching for other Trails asking this daemon to release a device it owns. `release`
    /// runs when a request arrives and again on every watch tick while the request stands and this
    /// daemon still owns the device, so it must be idempotent and must not wait for the Session to
    /// end: it starts letting go and reports progress through `report_release_phase`.
    fn watch_release_requests(&self, release: ReleaseRequestHandler);

    /// Tells the Trail waiting on a release request where this daemon is in letting the device go.
    fn report_release_phase(&self, device_id: &DeviceId, phase: DeviceReleasePhase);

    /// Stops the watch.
    fn stop_watching(&self);
}

string_enum! {
    /// Where the holder of a device is in letting it go, as the asking Trail reads it.
    pub enum DeviceReleasePhase {
        /// The holder saw the request.
        Acknowledged = "acknowledged",
        /// Its Session is starting or ending; the device goes when it ends.
        Retiring = "retiring",
        /// Its Session ended without proving the Runner gone; it is checking before it lets go.
        Recovering = "recovering",
    }
}

/// One device owned by this daemon until `release`.
pub trait DeviceOwnership: Send + Sync {
    fn release(&self);
}

/// The Trail that owns a device, as the user can recognize it.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceHolder {
    #[serde(rename = "processID")]
    pub process_id: i32,
    /// The data folder of the holding daemon: what tells one Trail from another.
    pub data_home: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub executable: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub build_identity: Option<String>,
    /// Wall-clock milliseconds since 1970 when it took the device.
    pub since_milliseconds: i64,
}

impl DeviceHolder {
    /// The `device_in_use` error a daemon answers with while this holder owns `device_id`.
    pub fn in_use_error(&self, device_id: &DeviceId, message: Option<&str>) -> TrailError {
        let mut error = TrailError::new(
            TrailErrorCode::DeviceInUse,
            message.unwrap_or(concat!("Another Trail on ", this_host!(), " is using this device.")),
        )
        .detail("deviceId", device_id.as_str())
        .detail("holderProcessId", self.process_id.to_string())
        .detail("holderDataHome", &self.data_home)
        .detail("holderSince", self.since_milliseconds.to_string());
        if let Some(executable) = &self.executable {
            error = error.detail("holderExecutable", executable);
        }
        if let Some(build) = &self.build_identity {
            error = error.detail("holderBuild", build);
        }
        error
    }
}

/// A Runtime with no other Trail to meet: owns every device it opens, never asked to let one go.
#[derive(Clone, Default)]
pub struct UnsharedDeviceOwnershipRegistry {
    owned: OwnedDeviceSet,
}

impl UnsharedDeviceOwnershipRegistry {
    pub fn new() -> Self {
        Self::default()
    }
}

#[async_trait]
impl DeviceOwnershipRegistry for UnsharedDeviceOwnershipRegistry {
    fn acquire(&self, device_id: &DeviceId) -> TrailResult<Box<dyn DeviceOwnership>> {
        self.owned.insert(device_id.clone());
        Ok(Box::new(UnsharedDeviceOwnership {
            owned: self.owned.clone(),
            device_id: Mutex::new(Some(device_id.clone())),
        }))
    }

    fn owned_devices(&self) -> EventStream<BTreeSet<DeviceId>> {
        self.owned.observe()
    }

    fn foreign_holder(&self, _: &DeviceId) -> Option<DeviceHolder> {
        None
    }

    async fn request_release(&self, _: &DeviceId, _: u64) -> TrailResult<Option<DeviceHolder>> {
        Ok(None)
    }

    fn watch_release_requests(&self, _: ReleaseRequestHandler) {}

    fn report_release_phase(&self, _: &DeviceId, _: DeviceReleasePhase) {}

    fn stop_watching(&self) {}
}

struct UnsharedDeviceOwnership {
    owned: OwnedDeviceSet,
    /// Taken by the first release.
    device_id: Mutex<Option<DeviceId>>,
}

impl DeviceOwnership for UnsharedDeviceOwnership {
    fn release(&self) {
        if let Some(device_id) = crate::locked(&self.device_id).take() {
            self.owned.remove(&device_id);
        }
    }
}

#[derive(Default)]
struct OwnedState {
    devices: BTreeSet<DeviceId>,
    next_id: u64,
    observers: HashMap<u64, EventSender<BTreeSet<DeviceId>>>,
}

/// The devices a daemon owns, for registries to publish to their observers.
#[derive(Clone, Default)]
pub struct OwnedDeviceSet {
    state: Arc<Mutex<OwnedState>>,
}

impl OwnedDeviceSet {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn current(&self) -> BTreeSet<DeviceId> {
        crate::locked(&self.state).devices.clone()
    }

    pub fn insert(&self, device_id: DeviceId) {
        self.update(|devices| devices.insert(device_id));
    }

    pub fn remove(&self, device_id: &DeviceId) {
        self.update(|devices| devices.remove(device_id));
    }

    pub fn observe(&self) -> EventStream<BTreeSet<DeviceId>> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let id = {
            // Registering and sending under the lock: no change can slip in between and arrive first.
            let mut state = crate::locked(&self.state);
            state.next_id += 1;
            let id = state.next_id;
            sender.send(state.devices.clone());
            state.observers.insert(id, sender.clone());
            id
        };
        let state = Arc::downgrade(&self.state);
        sender.on_termination(move |_| {
            if let Some(state) = state.upgrade() {
                // Dropped after the lock: dropping a sender touches its stream.
                let removed = crate::locked(&state).observers.remove(&id);
                drop(removed);
            }
        });
        stream
    }

    /// Sends under the lock (a send never blocks), so observers see the sets in the order they
    /// happened: keeping only the newest, a stale set delivered last would be the one kept.
    fn update(&self, change: impl FnOnce(&mut BTreeSet<DeviceId>) -> bool) {
        let mut state = crate::locked(&self.state);
        if !change(&mut state.devices) {
            return;
        }
        for observer in state.observers.values() {
            observer.send(state.devices.clone());
        }
    }
}
