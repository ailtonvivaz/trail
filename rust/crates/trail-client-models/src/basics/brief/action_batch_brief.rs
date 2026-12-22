use serde::{Deserialize, Serialize};

use super::{ElementStateBrief, ScreenBrief};
use crate::basics::{
    PerceptionFormat, TrailActionBatchResult, TrailActionBatchStepResult,
    TrailActionBatchStepVerdict, TrailActionBatchVerdict, TrailElementAssertion,
};

/// One step of a batch, in the brief form: what it was and how it ended.
///
/// Only when they exist: `title`, `code` and `message` (the step failed or was cancelled),
/// `effectUncertain` and `note`. Not in it: the tool (the summary starts with it) and the duration.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ActionBatchStepBrief {
    pub summary: String,
    pub verdict: TrailActionBatchStepVerdict,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub code: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub effect_uncertain: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
}

impl From<&TrailActionBatchStepResult> for ActionBatchStepBrief {
    fn from(step: &TrailActionBatchStepResult) -> Self {
        Self {
            summary: step.summary.clone(),
            verdict: step.verdict,
            title: step.title.clone(),
            code: step.code.clone(),
            message: step.message.clone(),
            effect_uncertain: (step.effect_uncertain == Some(true)).then_some(true),
            note: step.note.clone(),
        }
    }
}

/// The brief form of a batch: its verdict, a line per step, the step that stopped it (1-based, as a
/// person counts) and the screen after the last step that ran. Steps skipped after a stop are
/// counted, not listed. Not in it: timestamps, the device and the full answer of each step
/// (`get_batch` / `trail batch show` read them by `batchId`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ActionBatchBrief {
    pub batch_id: String,
    pub verdict: TrailActionBatchVerdict,
    pub steps: Vec<ActionBatchStepBrief>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub stopped_at: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub skipped: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub screen: Option<ScreenBrief>,
}

impl ActionBatchBrief {
    pub fn new(result: &TrailActionBatchResult, format: PerceptionFormat) -> Self {
        let ran: Vec<ActionBatchStepBrief> = result
            .steps
            .iter()
            .filter(|step| {
                !matches!(
                    step.verdict,
                    TrailActionBatchStepVerdict::Skipped | TrailActionBatchStepVerdict::Pending
                )
            })
            .map(ActionBatchStepBrief::from)
            .collect();
        let skipped = (result.steps.len() - ran.len()) as i64;
        Self {
            batch_id: result.batch_id.clone(),
            verdict: result.verdict,
            steps: ran,
            stopped_at: result.stopped_at.map(|index| index + 1),
            skipped: (skipped > 0).then_some(skipped),
            screen: result
                .synchronization
                .as_ref()
                .and_then(|synchronization| synchronization.terminal_snapshot.as_deref())
                .map(|snapshot| ScreenBrief::new(snapshot, format)),
        }
    }
}

/// The brief form of an assertion: whether it held, the element's last state and the screen read.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ElementAssertionBrief {
    pub passed: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub element: Option<ElementStateBrief>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub screen: Option<ScreenBrief>,
}

impl ElementAssertionBrief {
    pub fn new(assertion: &TrailElementAssertion, format: PerceptionFormat) -> Self {
        Self {
            passed: assertion.passed,
            element: assertion
                .synchronization
                .element
                .as_ref()
                .map(ElementStateBrief::from),
            screen: assertion
                .synchronization
                .terminal_snapshot
                .as_deref()
                .map(|snapshot| ScreenBrief::new(snapshot, format)),
        }
    }
}
