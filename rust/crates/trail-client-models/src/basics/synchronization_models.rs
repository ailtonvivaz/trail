//! Waiting for the screen to change or settle.

use serde::{Deserialize, Serialize};

use super::support::{is_blank_scalar, is_control_scalar, trimmed};
use super::{
    ElementWaitOutcome, PerceptionSnapshot, ResponseMetadata, TrailClientError,
    TrailClientErrorCode,
};

crate::wire_enum! {
    SynchronizationMode {
        Dispatch => "dispatch",
        Change => "change",
        Settled => "settled",
        // Explicit waits only: one element condition. An input refuses it.
        Element => "element",
    }
}

crate::wire_enum! {
    SynchronizationSignal {
        Semantic => "semantic",
        Visual => "visual",
        SemanticAndVisual => "semanticAndVisual",
    }
}

impl SynchronizationSignal {
    pub fn includes_semantic(self) -> bool {
        self != Self::Visual
    }

    pub fn includes_visual(self) -> bool {
        self != Self::Semantic
    }
}

crate::wire_enum! {
    SynchronizationTerminal {
        Changed => "changed",
        Settled => "settled",
        // The element condition of an `element` wait held.
        Satisfied => "satisfied",
        TimedOut => "timedOut",
        Failed => "failed",
    }
}

pub struct SynchronizationLimits;

impl SynchronizationLimits {
    pub const MAXIMUM_TIMEOUT_MILLISECONDS: u64 = 60_000;
    pub const MINIMUM_POLL_INTERVAL_MILLISECONDS: u64 = 10;
    pub const MAXIMUM_POLL_INTERVAL_MILLISECONDS: u64 = 5_000;
    pub const MAXIMUM_QUIET_WINDOW_MILLISECONDS: u64 = 10_000;
    pub const MAXIMUM_VISUAL_DIFFERENCE_THRESHOLD_PERMILLE: u16 = 1_000;
    pub const DEFAULT_VISUAL_DIFFERENCE_THRESHOLD_PERMILLE: u16 = 20;
    pub const DEFAULT_TIMEOUT_MILLISECONDS: u64 = 10_000;
    pub const DEFAULT_POLL_INTERVAL_MILLISECONDS: u64 = 100;
    pub const DEFAULT_QUIET_WINDOW_MILLISECONDS: u64 = 300;
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(try_from = "CompletionPolicySource")]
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

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CompletionPolicySource {
    mode: SynchronizationMode,
    signal: Option<SynchronizationSignal>,
    #[serde(rename = "applicationId")]
    application_id: Option<String>,
    timeout_milliseconds: u64,
    poll_interval_milliseconds: u64,
    quiet_window_milliseconds: u64,
    visual_difference_threshold_permille: Option<u16>,
}

impl TryFrom<CompletionPolicySource> for InputCompletionPolicy {
    type Error = TrailClientError;

    fn try_from(source: CompletionPolicySource) -> Result<Self, Self::Error> {
        let mut options = CompletionOptions::new(source.mode);
        options.signal = source.signal.unwrap_or(SynchronizationSignal::Semantic);
        options.application_id = source.application_id;
        options.timeout_milliseconds = source.timeout_milliseconds;
        options.poll_interval_milliseconds = source.poll_interval_milliseconds;
        options.quiet_window_milliseconds = source.quiet_window_milliseconds;
        options.visual_difference_threshold_permille = source
            .visual_difference_threshold_permille
            .unwrap_or(SynchronizationLimits::DEFAULT_VISUAL_DIFFERENCE_THRESHOLD_PERMILLE);
        InputCompletionPolicy::new(options)
    }
}

/// What an [`InputCompletionPolicy`] is built from, holding the default limits until changed.
#[derive(Debug, Clone)]
pub struct CompletionOptions {
    pub mode: SynchronizationMode,
    pub signal: SynchronizationSignal,
    pub application_id: Option<String>,
    pub timeout_milliseconds: u64,
    pub poll_interval_milliseconds: u64,
    pub quiet_window_milliseconds: u64,
    pub visual_difference_threshold_permille: u16,
}

impl CompletionOptions {
    pub fn new(mode: SynchronizationMode) -> Self {
        Self {
            mode,
            signal: SynchronizationSignal::Semantic,
            application_id: None,
            timeout_milliseconds: SynchronizationLimits::DEFAULT_TIMEOUT_MILLISECONDS,
            poll_interval_milliseconds: SynchronizationLimits::DEFAULT_POLL_INTERVAL_MILLISECONDS,
            quiet_window_milliseconds: SynchronizationLimits::DEFAULT_QUIET_WINDOW_MILLISECONDS,
            visual_difference_threshold_permille:
                SynchronizationLimits::DEFAULT_VISUAL_DIFFERENCE_THRESHOLD_PERMILLE,
        }
    }
}

impl InputCompletionPolicy {
    pub fn new(options: CompletionOptions) -> Result<Self, TrailClientError> {
        let CompletionOptions {
            mode,
            signal,
            application_id,
            timeout_milliseconds,
            poll_interval_milliseconds,
            quiet_window_milliseconds,
            visual_difference_threshold_permille,
        } = options;
        if let Some(application_id) = &application_id {
            validate_application_id(application_id)?;
        }
        if timeout_milliseconds == 0
            || timeout_milliseconds > SynchronizationLimits::MAXIMUM_TIMEOUT_MILLISECONDS
        {
            return Err(invalid(
                "Synchronization timeout must be in 1...60000 milliseconds.",
            ));
        }
        if poll_interval_milliseconds < SynchronizationLimits::MINIMUM_POLL_INTERVAL_MILLISECONDS
            || poll_interval_milliseconds
                > SynchronizationLimits::MAXIMUM_POLL_INTERVAL_MILLISECONDS
            || poll_interval_milliseconds > timeout_milliseconds
        {
            return Err(invalid(
                "Synchronization poll interval is outside its bounded timeout.",
            ));
        }
        if quiet_window_milliseconds == 0
            || quiet_window_milliseconds > SynchronizationLimits::MAXIMUM_QUIET_WINDOW_MILLISECONDS
            || quiet_window_milliseconds > timeout_milliseconds
        {
            return Err(invalid(
                "Synchronization quiet window is outside its bounded timeout.",
            ));
        }
        if visual_difference_threshold_permille == 0
            || visual_difference_threshold_permille
                > SynchronizationLimits::MAXIMUM_VISUAL_DIFFERENCE_THRESHOLD_PERMILLE
        {
            return Err(invalid(
                "Visual synchronization threshold must be in 1...1000 permille.",
            ));
        }
        Ok(Self {
            mode,
            signal,
            application_id,
            timeout_milliseconds,
            poll_interval_milliseconds,
            quiet_window_milliseconds,
            visual_difference_threshold_permille,
        })
    }

    /// The policy that returns as soon as the action was sent.
    pub fn dispatch() -> Self {
        let options = CompletionOptions::new(SynchronizationMode::Dispatch);
        Self {
            mode: options.mode,
            signal: options.signal,
            application_id: options.application_id,
            timeout_milliseconds: options.timeout_milliseconds,
            poll_interval_milliseconds: options.poll_interval_milliseconds,
            quiet_window_milliseconds: options.quiet_window_milliseconds,
            visual_difference_threshold_permille: options.visual_difference_threshold_permille,
        }
    }
}

fn invalid(message: &str) -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::InvalidArgument, message)
}

fn validate_application_id(application_id: &str) -> Result<(), TrailClientError> {
    if trimmed(application_id) != application_id
        || application_id.is_empty()
        || application_id.len() > 255
        || application_id
            .chars()
            .any(|c| is_blank_scalar(c) || is_control_scalar(c))
    {
        return Err(invalid("The synchronization application ID is invalid."));
    }
    Ok(())
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ObservationReference {
    #[serde(rename = "snapshotId")]
    pub snapshot_id: String,
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "applicationId")]
    pub application_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    #[serde(rename = "mutationSequence")]
    pub mutation_sequence: u64,
    #[serde(rename = "semanticFingerprint")]
    pub semantic_fingerprint: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct VisualObservationReference {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    #[serde(rename = "mutationSequence")]
    pub mutation_sequence: u64,
    pub epoch: u64,
    pub sequence: u64,
    pub fingerprint: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SynchronizationTiming {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub first_change_nanoseconds: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub settle_nanoseconds: Option<u64>,
    pub total_nanoseconds: u64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SynchronizationResult {
    pub mode: SynchronizationMode,
    pub signal: SynchronizationSignal,
    pub terminal: SynchronizationTerminal,
    pub changed: bool,
    pub observation_count: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub baseline: Option<ObservationReference>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub terminal_snapshot: Option<Box<PerceptionSnapshot>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub visual_baseline: Option<VisualObservationReference>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub terminal_visual_observation: Option<VisualObservationReference>,
    pub timing: SynchronizationTiming,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub failure_code: Option<super::TrailClientErrorCode>,
    /// The element wait's answer: only when `mode` is `element`, and whenever a read completed.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub element: Option<ElementWaitOutcome>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SynchronizationWaitResult {
    pub synchronization: SynchronizationResult,
    pub metadata: ResponseMetadata,
}
