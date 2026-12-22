//! Waiting for one element.

use serde::{Deserialize, Serialize};

use super::support::is_control_scalar;
use super::{
    ElementQuery, InputLimits, PerceptionRole, ScreenRect, TrailClientError, TrailClientErrorCode,
};

crate::wire_enum! {
    /// How an element query found its element: its exact text, or the tolerant fallback (trimmed,
    /// NFC, case-insensitive) accepted only when one candidate was left.
    ElementMatchKind {
        Exact => "exact",
        Tolerant => "tolerant",
    }
}

crate::wire_enum! {
    /// What an element wait waits for.
    ElementWaitUntil {
        Appears => "appears",
        Disappears => "disappears",
        Actionable => "actionable",
        HasText => "hasText",
    }
}

crate::wire_enum! {
    /// The last state an element wait saw.
    ElementWaitState {
        NotFound => "notFound",
        Ambiguous => "ambiguous",
        Offscreen => "offscreen",
        Disabled => "disabled",
        Moving => "moving",
        Covered => "covered",
        // Nothing matched while a system surface covers the app: the element may exist behind it.
        // `systemOwner` names who draws it.
        SystemOverlay => "systemOverlay",
        TextMismatch => "textMismatch",
        Present => "present",
        Actionable => "actionable",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(try_from = "ConditionSource")]
#[non_exhaustive]
pub struct ElementWaitCondition {
    pub query: ElementQuery,
    pub until: ElementWaitUntil,
    /// Only for `hasText`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
}

#[derive(Deserialize)]
struct ConditionSource {
    query: ElementQuery,
    until: ElementWaitUntil,
    text: Option<String>,
}

impl TryFrom<ConditionSource> for ElementWaitCondition {
    type Error = TrailClientError;

    fn try_from(source: ConditionSource) -> Result<Self, Self::Error> {
        Self::new(source.query, source.until, source.text)
    }
}

impl ElementWaitCondition {
    pub fn new(
        query: ElementQuery,
        until: ElementWaitUntil,
        text: Option<String>,
    ) -> Result<Self, TrailClientError> {
        if until == ElementWaitUntil::HasText {
            let valid = text.as_deref().is_some_and(|text| {
                !text.is_empty()
                    && text.len() <= InputLimits::MAXIMUM_SELECTOR_BYTES
                    && !text.chars().any(is_control_scalar)
            });
            if !valid {
                return Err(TrailClientError::new(
                    TrailClientErrorCode::InvalidArgument,
                    "An element wait for text needs a non-empty text without control characters.",
                ));
            }
        } else if text.is_some() {
            return Err(TrailClientError::new(
                TrailClientErrorCode::InvalidArgument,
                "`text` only applies to an element wait until hasText.",
            ));
        }
        Ok(Self { query, until, text })
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ElementWaitElement {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub accessibility_identifier: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub role: Option<PerceptionRole>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub frame_in_screen_points: Option<ScreenRect>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
    pub on_screen: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ElementWaitOutcome {
    pub until: ElementWaitUntil,
    pub satisfied: bool,
    pub state: ElementWaitState,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub matched_by: Option<ElementMatchKind>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text_matched_by: Option<ElementMatchKind>,
    pub candidate_count: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub element: Option<ElementWaitElement>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub covered_by: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub system_owner: Option<String>,
}
