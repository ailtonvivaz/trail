use serde::{Deserialize, Serialize};

use super::ScreenBrief;
use crate::basics::{
    ElementWaitOutcome, ElementWaitState, PerceptionFormat, SynchronizationResult,
    SynchronizationTerminal, SynchronizationWaitResult, TrailClientErrorCode,
};

/// What an element wait or an element-targeted action reports: the last state it saw.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ElementStateBrief {
    pub state: ElementWaitState,
}

impl From<&ElementWaitOutcome> for ElementStateBrief {
    fn from(outcome: &ElementWaitOutcome) -> Self {
        Self {
            state: outcome.state,
        }
    }
}

/// The brief form of a wait: how it ended, whether the screen changed and the screen after it, in
/// the same shape an action with a wait carries. Not in it: the mode, signal, observation count,
/// timing and the `baseline` and visual references.
///
/// `failureCode` only when the wait failed; `element` only for an element wait.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SynchronizationBrief {
    pub terminal: SynchronizationTerminal,
    pub changed: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub screen: Option<ScreenBrief>,
    #[serde(rename = "failureCode", skip_serializing_if = "Option::is_none")]
    pub failure_code: Option<TrailClientErrorCode>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub element: Option<ElementStateBrief>,
}

impl SynchronizationBrief {
    pub fn new(result: &SynchronizationResult, format: PerceptionFormat) -> Self {
        Self {
            terminal: result.terminal,
            changed: result.changed,
            screen: result
                .terminal_snapshot
                .as_deref()
                .map(|snapshot| ScreenBrief::new(snapshot, format)),
            failure_code: result.failure_code,
            element: result.element.as_ref().map(ElementStateBrief::from),
        }
    }

    pub fn of_wait(wait: &SynchronizationWaitResult, format: PerceptionFormat) -> Self {
        Self::new(&wait.synchronization, format)
    }
}
