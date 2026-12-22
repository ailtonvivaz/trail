//! The last observation this server handed to the agent, per device and application.
//! `wait_for_screen_change` waits for a change from it, so the agent carries no baseline between calls.
//!
//! One instance per server; there is no global state. A stdio server serves one agent, so with
//! parallel reads the last one recorded wins, which is the screen the agent received last.
//!
//! An observation is stored under the canonical device id of its reference and under the device
//! selector of the call that produced it (`@started`, a name or a short reference), because a later
//! wait may name the device either way.

use std::collections::HashMap;
use std::sync::{Mutex, MutexGuard, PoisonError};

use trail_client_models::{
    ObservationReference, PerceptionSnapshot, SynchronizationResult, VisualObservationReference,
};

#[derive(Debug, Clone, PartialEq)]
pub struct Observation {
    pub semantic: ObservationReference,
    pub visual: Option<VisualObservationReference>,
}

#[derive(Debug, Default)]
struct State {
    /// By device key and application.
    observations: HashMap<(String, String), Observation>,
    /// The application of the latest observation per device key, for a wait that names none.
    latest_application: HashMap<String, String>,
}

#[derive(Debug, Default)]
pub struct ObservationMemory {
    state: Mutex<State>,
}

impl ObservationMemory {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Remembers `semantic` (and `visual`, when the observation carried one) as the last thing the
    /// agent saw. A newer semantic observation replaces the visual reference too: a reference from an
    /// older read would make a visual change fire on what the agent already saw.
    pub fn record(
        &self,
        semantic: &ObservationReference,
        visual: Option<&VisualObservationReference>,
        device_selector: Option<&str>,
    ) {
        let observation = Observation { semantic: semantic.clone(), visual: visual.cloned() };
        let selector = device_selector.filter(|selector| !selector.is_empty() && *selector != semantic.device_id);
        let mut state = self.state();
        for device in std::iter::once(semantic.device_id.as_str()).chain(selector) {
            state.observations.insert((device.to_owned(), semantic.application_id.clone()), observation.clone());
            state.latest_application.insert(device.to_owned(), semantic.application_id.clone());
        }
    }

    pub fn record_snapshot(&self, snapshot: &PerceptionSnapshot, device_selector: Option<&str>) {
        self.record(&snapshot.reference(), None, device_selector);
    }

    /// The screen a synchronization delivered (an action's wait or a wait), when it delivered one.
    pub fn record_synchronization(&self, synchronization: &SynchronizationResult, device_selector: Option<&str>) {
        if let Some(snapshot) = &synchronization.terminal_snapshot {
            self.record(&snapshot.reference(), synchronization.terminal_visual_observation.as_ref(), device_selector);
        }
    }

    /// The last observation for `device_id` (canonical id or the selector it was recorded under) and
    /// `application_id`; without an application, the device's latest.
    pub fn last_observation(&self, device_id: &str, application_id: Option<&str>) -> Option<Observation> {
        let state = self.state();
        let application = application_id.or_else(|| state.latest_application.get(device_id).map(String::as_str))?;
        state.observations.get(&(device_id.to_owned(), application.to_owned())).cloned()
    }
}
