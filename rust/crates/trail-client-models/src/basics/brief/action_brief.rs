use serde::{Deserialize, Serialize};

use super::{ElementStateBrief, ScreenBrief, ScrollMovement, SynchronizationBrief};
use crate::basics::{
    ActionReceipt, ElementMatchKind, InputOutcome, PerceptionFormat, SynchronizationMode,
    SynchronizationTerminal, TrailClientErrorCode, TypedFieldReading,
};

/// What the field holds after a `type` or `fill`, as read: never compared with the text sent, since
/// an input mask may format it. `secure` and `clipped` appear only when true.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct FieldBrief {
    /// Absent for a secure field.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub secure: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub clipped: Option<bool>,
}

impl FieldBrief {
    pub fn new(value: Option<String>, secure: bool, clipped: bool) -> Self {
        Self {
            value,
            secure: secure.then_some(true),
            clipped: clipped.then_some(true),
        }
    }
}

impl From<&TypedFieldReading> for FieldBrief {
    fn from(reading: &TypedFieldReading) -> Self {
        Self::new(reading.value.clone(), reading.secure, reading.clipped)
    }
}

/// The brief form of an input receipt. With no wait (`completion: dispatch`) it is only the verdict
/// (`outcome`); with a wait it adds whether the screen changed, how the wait ended and the screen
/// after the action.
///
/// Only when they exist: `failureCode` (the wait after the action failed: `terminal` is `failed`),
/// `matchedBy` (the tolerant fallback; an exact match is the default), `field` (the text field after
/// `type`/`fill`), `scrolled` (`scrollIntoView` scrolled first) and `element.state` (an element
/// wait). Not in it: ids of the action, session, generation and sequence, the echo of the request,
/// timing, geometry and `metadata`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ActionBrief {
    pub outcome: InputOutcome,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub changed: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub terminal: Option<SynchronizationTerminal>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub failure_code: Option<TrailClientErrorCode>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub screen: Option<ScreenBrief>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub matched_by: Option<ElementMatchKind>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub field: Option<FieldBrief>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub scrolled: Option<ScrollMovement>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub element: Option<ElementStateBrief>,
}

impl ActionBrief {
    pub fn outcome_only(outcome: InputOutcome) -> Self {
        Self {
            outcome,
            changed: None,
            terminal: None,
            failure_code: None,
            screen: None,
            matched_by: None,
            field: None,
            scrolled: None,
            element: None,
        }
    }

    pub fn new(receipt: &ActionReceipt, format: PerceptionFormat) -> Self {
        // A `dispatch` result carries no verdict of a wait: nothing was waited for.
        let brief = receipt
            .synchronization
            .as_ref()
            .filter(|wait| wait.mode != SynchronizationMode::Dispatch)
            .map(|wait| SynchronizationBrief::new(wait, format));
        let mut result = Self::outcome_only(receipt.outcome);
        if let Some(brief) = brief {
            // A wait that failed did not observe the screen after the action: whether it changed is
            // unknown, and `unchanged` would be a claim nobody checked.
            result.changed =
                (brief.terminal != SynchronizationTerminal::Failed).then_some(brief.changed);
            result.terminal = Some(brief.terminal);
            result.failure_code = brief.failure_code;
            result.screen = brief.screen;
            result.element = brief.element;
        }
        result.matched_by = receipt
            .resolution
            .as_ref()
            .and_then(|resolution| resolution.matched_by)
            .filter(|kind| *kind != ElementMatchKind::Exact);
        result.field = receipt.typed_field.as_ref().map(FieldBrief::from);
        result.scrolled = receipt.scroll.as_ref().map(ScrollMovement::from);
        result
    }
}
