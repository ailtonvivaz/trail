use crate::location_models::{LocationAppliedProvenance, LocationAppliedState, LocationCoordinates};
use crate::location_persisted_state_store::{LocationPersistedEntry, LocationPersistedStateStore};
use crate::location_place::LocationPlace;
use crate::location_places_models::LOG;
use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard};
use time::OffsetDateTime;
use trail_base::{DeviceId, DeviceNamespace};
use trail_logging::LogValue;
use trail_stream::{
    RuntimeLifecycleEvent, RuntimeLifecycleEventSink, RuntimeLifecycleTerminalReason, RuntimeLifecycleTransition,
    RuntimeSessionLifecyclePhase,
};

/// One Session of one device.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct LocationSessionKey {
    pub device_id: DeviceId,
    pub session_id: String,
    pub generation: u64,
}

impl LocationSessionKey {
    pub fn new(device_id: DeviceId, session_id: impl Into<String>, generation: u64) -> Self {
        Self { device_id, session_id: session_id.into(), generation }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum TrackedState {
    Unknown,
    Applied(LocationAppliedState),
}

pub struct LocationAppliedStateStore {
    states: Mutex<HashMap<LocationSessionKey, TrackedState>>,
    persistence: Option<Arc<LocationPersistedStateStore>>,
}

impl LocationAppliedStateStore {
    pub fn new(persistence: Option<Arc<LocationPersistedStateStore>>) -> Self {
        Self { states: Mutex::new(HashMap::new()), persistence }
    }

    fn lock(&self) -> MutexGuard<'_, HashMap<LocationSessionKey, TrackedState>> {
        // Every change is one insert or filter, so a panic cannot leave the map half changed.
        self.states.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub fn state(&self, key: &LocationSessionKey) -> TrackedState {
        let mut states = self.lock();
        activate(key, &mut states);
        states.get(key).cloned().unwrap_or(TrackedState::Unknown)
    }

    /// The state for devices that cannot be read back: when this Session knows nothing, the last
    /// location persisted for the device (a daemon restart lost the in-memory one) is adopted as
    /// applied, `direct`, but only when it was applied on the boot the device is on now (a device
    /// that restarted or was erased while the daemon was down shows its own location again).
    pub fn state_adopting_persisted(&self, key: &LocationSessionKey, boot_identity: &str) -> TrackedState {
        let current = self.state(key);
        if current != TrackedState::Unknown {
            return current;
        }
        let Some(persistence) = &self.persistence else { return current };
        let Some(entry) = persistence.entry(&key.device_id) else { return current };
        if entry.boot_identity != boot_identity {
            LOG.debug(
                "Persisted location belongs to another boot of the device; dropping it",
                &[("device", LogValue::private(key.device_id.as_str()))],
            );
            persistence.remove(&key.device_id);
            return current;
        }
        TrackedState::Applied(self.update(key, |revision| LocationAppliedState::Set {
            coordinates: entry.coordinates,
            provenance: LocationAppliedProvenance::Direct,
            revision,
            place: entry.place,
        }))
    }

    /// A trip steps once a second, so its steps stay in memory; `persist_current` writes the
    /// position it stops on (pause, stop, completion, failure). Every other provenance persists
    /// at once.
    pub fn record_set(
        &self,
        coordinates: LocationCoordinates,
        place: Option<LocationPlace>,
        provenance: LocationAppliedProvenance,
        key: &LocationSessionKey,
        boot_identity: &str,
    ) -> LocationAppliedState {
        let applied = self.update(key, |revision| LocationAppliedState::Set {
            coordinates,
            provenance,
            revision,
            place: place.clone(),
        });
        if provenance != LocationAppliedProvenance::Trip {
            self.persist(coordinates, place, &key.device_id, boot_identity);
        }
        applied
    }

    /// Writes the Session's in-memory applied position (a trip's last step) to disk.
    pub fn persist_current(&self, key: &LocationSessionKey, boot_identity: &str) {
        let TrackedState::Applied(LocationAppliedState::Set { coordinates, place, .. }) = self.state(key) else {
            return;
        };
        self.persist(coordinates, place, &key.device_id, boot_identity);
    }

    fn persist(
        &self,
        coordinates: LocationCoordinates,
        place: Option<LocationPlace>,
        device_id: &DeviceId,
        boot_identity: &str,
    ) {
        if let Some(persistence) = &self.persistence {
            persistence.save(
                LocationPersistedEntry {
                    coordinates,
                    place,
                    applied_at: OffsetDateTime::now_utc(),
                    boot_identity: boot_identity.to_owned(),
                },
                device_id,
            );
        }
    }

    pub fn record_clear(
        &self,
        provenance: LocationAppliedProvenance,
        key: &LocationSessionKey,
    ) -> LocationAppliedState {
        let applied = self.update(key, |revision| LocationAppliedState::Cleared { provenance, revision });
        if let Some(persistence) = &self.persistence {
            persistence.remove(&key.device_id);
        }
        applied
    }

    fn track(&self, event: &RuntimeLifecycleEvent) {
        let RuntimeLifecycleTransition::Session { to: destination, .. } = event.transition else { return };
        if ends_persisted_location(event, destination)
            && let Some(persistence) = &self.persistence
        {
            persistence.remove(&event.device_id);
        }
        let mut states = self.lock();
        match destination {
            RuntimeSessionLifecyclePhase::Creating => states.retain(|key, _| key.device_id != event.device_id),
            RuntimeSessionLifecyclePhase::Retiring
            | RuntimeSessionLifecyclePhase::Quarantined
            | RuntimeSessionLifecyclePhase::Vacant
            | RuntimeSessionLifecyclePhase::Closed => match (&event.session_id, event.generation) {
                (Some(session_id), Some(generation)) => {
                    states.remove(&LocationSessionKey::new(event.device_id.clone(), session_id.clone(), generation));
                }
                _ => states.retain(|key, _| key.device_id != event.device_id),
            },
            RuntimeSessionLifecyclePhase::Ready => {}
        }
    }

    pub fn entry_count(&self) -> usize {
        self.lock().len()
    }

    fn update(
        &self,
        key: &LocationSessionKey,
        make_state: impl FnOnce(u64) -> LocationAppliedState,
    ) -> LocationAppliedState {
        let mut states = self.lock();
        activate(key, &mut states);
        let revision = match states.get(key) {
            Some(TrackedState::Applied(state)) => state.revision().saturating_add(1),
            _ => 1,
        };
        let applied = make_state(revision);
        states.insert(key.clone(), TrackedState::Applied(applied.clone()));
        applied
    }
}

fn activate(key: &LocationSessionKey, states: &mut HashMap<LocationSessionKey, TrackedState>) {
    states.retain(|other, _| other.device_id != key.device_id || other == key);
    states.entry(key.clone()).or_insert(TrackedState::Unknown);
}

/// A persisted point must not outlive what put it there: the device restarting or being erased
/// (the Session ends as a device transition or change) and, on an iPhone, the Session itself
/// (Trail puts the real location back when it ends). A daemon restart alone (`Creating`) keeps it.
fn ends_persisted_location(event: &RuntimeLifecycleEvent, destination: RuntimeSessionLifecyclePhase) -> bool {
    use RuntimeSessionLifecyclePhase::{Closed, Creating, Quarantined, Ready, Retiring, Vacant};
    match destination {
        Creating | Ready => false,
        Retiring | Quarantined | Vacant | Closed => {
            event.device_id.namespace() == DeviceNamespace::IosDevice
                || matches!(
                    event.terminal.as_ref().map(|terminal| terminal.reason),
                    Some(
                        RuntimeLifecycleTerminalReason::DeviceTransition
                            | RuntimeLifecycleTerminalReason::DeviceChanged
                    )
                )
        }
    }
}

impl RuntimeLifecycleEventSink for LocationAppliedStateStore {
    fn record(&self, event: RuntimeLifecycleEvent) {
        self.track(&event);
    }
}

/// Keeps the applied state current with the Sessions before passing each event on.
pub struct LocationStateTrackingLifecycleSink {
    state_store: Arc<LocationAppliedStateStore>,
    downstream: Arc<dyn RuntimeLifecycleEventSink>,
}

impl LocationStateTrackingLifecycleSink {
    pub fn new(
        state_store: Arc<LocationAppliedStateStore>,
        downstream: Arc<dyn RuntimeLifecycleEventSink>,
    ) -> Self {
        Self { state_store, downstream }
    }
}

impl RuntimeLifecycleEventSink for LocationStateTrackingLifecycleSink {
    fn record(&self, event: RuntimeLifecycleEvent) {
        self.state_store.track(&event);
        self.downstream.record(event);
    }
}
