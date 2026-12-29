//! What a wait or an input completion waits for, and what it saw.

use std::sync::Arc;

use serde::{Deserialize, Serialize};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};

pub use trail_api::{SynchronizationMode, SynchronizationSignal, SynchronizationTerminal};

use super::{ElementWaitCondition, ElementWaitOutcome};
use crate::perception::{PerceptionRequest, PerceptionSnapshot};
use crate::stream::{VisualObservation, VisualObservationReference, visual_observation_limits};

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ObservationReference {
    #[serde(rename = "snapshotID")]
    pub snapshot_id: String,
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "applicationID")]
    pub application_id: String,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    #[serde(rename = "mutationSequence")]
    pub mutation_sequence: u64,
    #[serde(rename = "semanticFingerprint")]
    pub semantic_fingerprint: String,
}

/// Whether the signal reads the semantic snapshot.
pub fn includes_semantic(signal: SynchronizationSignal) -> bool {
    signal != SynchronizationSignal::Visual
}

/// Whether the signal reads the picture.
pub fn includes_visual(signal: SynchronizationSignal) -> bool {
    signal != SynchronizationSignal::Semantic
}

pub mod synchronization_limits {
    pub use trail_api::SCENARIO_STEP_TIMEOUT_MAX_MS;
    pub const MAXIMUM_TIMEOUT_MILLISECONDS: u64 = 60_000;
    pub const MINIMUM_POLL_INTERVAL_MILLISECONDS: u64 = 10;
    pub const MAXIMUM_POLL_INTERVAL_MILLISECONDS: u64 = 5_000;
    pub const MAXIMUM_QUIET_WINDOW_MILLISECONDS: u64 = 10_000;
    pub const DEFAULT_VISUAL_DIFFERENCE_THRESHOLD_PERMILLE: u16 = 20;
}

fn invalid(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, message)
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize)]
#[non_exhaustive]
pub struct InputCompletionPolicy {
    pub mode: SynchronizationMode,
    pub signal: SynchronizationSignal,
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    #[serde(rename = "timeoutMilliseconds")]
    pub timeout_milliseconds: u64,
    #[serde(rename = "pollIntervalMilliseconds")]
    pub poll_interval_milliseconds: u64,
    #[serde(rename = "quietWindowMilliseconds")]
    pub quiet_window_milliseconds: u64,
    #[serde(rename = "visualDifferenceThresholdPermille")]
    pub visual_difference_threshold_permille: u16,
}

impl InputCompletionPolicy {
    /// `mode` with the default signal, timeout, poll interval, quiet window and visual threshold.
    fn defaults(mode: SynchronizationMode) -> Self {
        Self {
            mode,
            signal: SynchronizationSignal::Semantic,
            application_id: None,
            timeout_milliseconds: 10_000,
            poll_interval_milliseconds: 100,
            quiet_window_milliseconds: 300,
            visual_difference_threshold_permille: synchronization_limits::DEFAULT_VISUAL_DIFFERENCE_THRESHOLD_PERMILLE,
        }
    }

    pub fn new(fields: InputCompletionPolicyFields) -> TrailResult<Self> {
        Self::validated(
            fields,
            synchronization_limits::MAXIMUM_TIMEOUT_MILLISECONDS,
            synchronization_limits::MINIMUM_POLL_INTERVAL_MILLISECONDS,
        )
    }

    /// Only for a step's own timeout. Batches already bound it to 60s when decoding the plan.
    pub fn for_step(fields: InputCompletionPolicyFields) -> TrailResult<Self> {
        // A step shorter than one poll has only its initial read.
        let minimum_poll = synchronization_limits::MINIMUM_POLL_INTERVAL_MILLISECONDS
            .min(fields.timeout_milliseconds.unwrap_or(u64::MAX));
        Self::validated(fields, synchronization_limits::SCENARIO_STEP_TIMEOUT_MAX_MS, minimum_poll)
    }

    fn validated(fields: InputCompletionPolicyFields, maximum: u64, minimum_poll: u64) -> TrailResult<Self> {
        let defaults = Self::defaults(fields.mode);
        let policy = Self {
            mode: fields.mode,
            signal: fields.signal.unwrap_or(defaults.signal),
            application_id: fields.application_id,
            timeout_milliseconds: fields.timeout_milliseconds.unwrap_or(defaults.timeout_milliseconds),
            poll_interval_milliseconds: fields
                .poll_interval_milliseconds
                .unwrap_or(defaults.poll_interval_milliseconds),
            quiet_window_milliseconds: fields.quiet_window_milliseconds.unwrap_or(defaults.quiet_window_milliseconds),
            visual_difference_threshold_permille: fields
                .visual_difference_threshold_permille
                .unwrap_or(defaults.visual_difference_threshold_permille),
        };
        if let Some(application_id) = &policy.application_id {
            PerceptionRequest::new(application_id.as_str())?;
        }
        let timeout = policy.timeout_milliseconds;
        if timeout == 0 || timeout > maximum {
            return Err(invalid(&format!("Synchronization timeout must be in 1...{maximum} milliseconds.")));
        }
        let poll = policy.poll_interval_milliseconds;
        if !((minimum_poll..=synchronization_limits::MAXIMUM_POLL_INTERVAL_MILLISECONDS).contains(&poll)
            && poll <= timeout)
        {
            return Err(invalid("Synchronization poll interval is outside its bounded timeout."));
        }
        let quiet = policy.quiet_window_milliseconds;
        if !(quiet > 0 && quiet <= synchronization_limits::MAXIMUM_QUIET_WINDOW_MILLISECONDS && quiet <= timeout) {
            return Err(invalid("Synchronization quiet window is outside its bounded timeout."));
        }
        let threshold = policy.visual_difference_threshold_permille;
        if !(threshold > 0 && threshold <= visual_observation_limits::MAXIMUM_DIFFERENCE_PERMILLE) {
            return Err(invalid("Visual synchronization threshold must be in 1...1000 permille."));
        }
        Ok(policy)
    }

    /// Done once the input is dispatched.
    pub fn dispatch() -> Self {
        Self::defaults(SynchronizationMode::Dispatch)
    }

    pub fn timeout_nanoseconds(&self) -> u64 {
        self.timeout_milliseconds * 1_000_000
    }

    /// This policy watching only the semantic signal; `None` when it has none to fall back on.
    pub fn dropping_visual_signal(&self) -> Option<Self> {
        (includes_semantic(self.signal) && includes_visual(self.signal))
            .then(|| Self { signal: SynchronizationSignal::Semantic, ..self.clone() })
    }

    pub fn poll_interval_nanoseconds(&self) -> u64 {
        self.poll_interval_milliseconds * 1_000_000
    }

    pub fn quiet_window_nanoseconds(&self) -> u64 {
        self.quiet_window_milliseconds * 1_000_000
    }
}

/// The parts of an [`InputCompletionPolicy`]; an absent one takes its default.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct InputCompletionPolicyFields {
    pub mode: SynchronizationMode,
    #[serde(default)]
    pub signal: Option<SynchronizationSignal>,
    #[serde(rename = "applicationId", default)]
    pub application_id: Option<String>,
    #[serde(rename = "timeoutMilliseconds")]
    pub timeout_milliseconds: Option<u64>,
    #[serde(rename = "pollIntervalMilliseconds")]
    pub poll_interval_milliseconds: Option<u64>,
    #[serde(rename = "quietWindowMilliseconds")]
    pub quiet_window_milliseconds: Option<u64>,
    #[serde(rename = "visualDifferenceThresholdPermille", default)]
    pub visual_difference_threshold_permille: Option<u16>,
}

impl InputCompletionPolicyFields {
    pub fn mode(mode: SynchronizationMode) -> Self {
        Self {
            mode,
            signal: None,
            application_id: None,
            timeout_milliseconds: None,
            poll_interval_milliseconds: None,
            quiet_window_milliseconds: None,
            visual_difference_threshold_permille: None,
        }
    }
}

impl<'de> Deserialize<'de> for InputCompletionPolicy {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        use serde::de::Error;
        let fields = InputCompletionPolicyFields::deserialize(deserializer)?;
        // The encoded form always carries these three.
        for (name, present) in [
            ("timeoutMilliseconds", fields.timeout_milliseconds.is_some()),
            ("pollIntervalMilliseconds", fields.poll_interval_milliseconds.is_some()),
            ("quietWindowMilliseconds", fields.quiet_window_milliseconds.is_some()),
        ] {
            if !present {
                return Err(D::Error::missing_field(name));
            }
        }
        Self::new(fields).map_err(|e| D::Error::custom(e.message))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct SynchronizationTiming {
    #[serde(rename = "firstChangeNanoseconds", default, skip_serializing_if = "Option::is_none")]
    pub first_change_nanoseconds: Option<u64>,
    #[serde(rename = "settleNanoseconds", default, skip_serializing_if = "Option::is_none")]
    pub settle_nanoseconds: Option<u64>,
    #[serde(rename = "totalNanoseconds")]
    pub total_nanoseconds: u64,
}

#[derive(Debug, Clone, PartialEq)]
pub struct SynchronizationResult {
    pub mode: SynchronizationMode,
    pub signal: SynchronizationSignal,
    pub terminal: SynchronizationTerminal,
    pub changed: bool,
    /// Whether the last picture seen still differs from the visual baseline. A change that came and
    /// went (a list that bounced at its end) leaves `changed` true and this false; it is also false
    /// when the wait did not watch the pixels.
    pub visual_difference_remains: bool,
    pub observation_count: usize,
    pub baseline: Option<ObservationReference>,
    pub terminal_snapshot: Option<Arc<PerceptionSnapshot>>,
    pub visual_baseline: Option<VisualObservationReference>,
    pub terminal_visual_observation: Option<VisualObservation>,
    pub timing: SynchronizationTiming,
    pub failure_code: Option<TrailErrorCode>,
    /// The failure spared the Session (see `SessionComponentFailure::spares_session`): the Runner
    /// was contained or the read was abandoned with its Runner kept; the observation failed, the
    /// Session did not.
    pub failure_contained: bool,
    /// The element wait's answer: only when `mode` is `element`, and whenever a read completed.
    pub element: Option<ElementWaitOutcome>,
}

impl SynchronizationResult {
    /// A result with no observation yet; set what was seen on the value.
    pub fn new(mode: SynchronizationMode, terminal: SynchronizationTerminal, timing: SynchronizationTiming) -> Self {
        Self {
            mode,
            signal: SynchronizationSignal::Semantic,
            terminal,
            changed: false,
            visual_difference_remains: false,
            observation_count: 0,
            baseline: None,
            terminal_snapshot: None,
            visual_baseline: None,
            terminal_visual_observation: None,
            timing,
            failure_code: None,
            failure_contained: false,
            element: None,
        }
    }

    /// The last screen read during the wait. With no completed observation, the wire evidence can
    /// still hold the baseline, including when Home succeeded by leaving the application.
    pub fn snapshot_after_settling(&self) -> Option<&PerceptionSnapshot> {
        self.terminal_snapshot.as_deref().filter(|_| self.observation_count > 0)
    }

    /// The same screen as `snapshot_after_settling`, shared instead of borrowed.
    pub fn shared_snapshot_after_settling(&self) -> Option<Arc<PerceptionSnapshot>> {
        self.terminal_snapshot.clone().filter(|_| self.observation_count > 0)
    }
}

#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct SynchronizationWaitRequest {
    pub application_id: Option<String>,
    pub policy: InputCompletionPolicy,
    pub baseline: Option<ObservationReference>,
    pub visual_baseline: Option<VisualObservationReference>,
    /// The element condition of an `element` wait; present exactly when `policy.mode` is `element`.
    pub element: Option<ElementWaitCondition>,
}

impl SynchronizationWaitRequest {
    pub fn new(
        application_id: Option<String>,
        policy: InputCompletionPolicy,
        baseline: Option<ObservationReference>,
        visual_baseline: Option<VisualObservationReference>,
        element: Option<ElementWaitCondition>,
    ) -> TrailResult<Self> {
        if let Some(application_id) = &application_id {
            PerceptionRequest::new(application_id.as_str())?;
        }
        if policy.mode == SynchronizationMode::Dispatch {
            return Err(invalid("An explicit wait requires change, settled or element mode."));
        }
        let element_mode = policy.mode == SynchronizationMode::Element;
        if element_mode != element.is_some() {
            return Err(invalid("An element condition goes with element mode, and element mode needs one."));
        }
        if element_mode
            && !(policy.signal == SynchronizationSignal::Semantic && baseline.is_none() && visual_baseline.is_none())
        {
            return Err(invalid("An element wait reads the element itself; it takes no signal or baseline."));
        }
        if policy.application_id.as_ref().is_some_and(|id| Some(id) != application_id.as_ref()) {
            return Err(invalid("Wait application identifiers must agree."));
        }
        Ok(Self { application_id, policy, baseline, visual_baseline, element })
    }
}
