//! What a field holds after a `type` or a `fill` (a clear included), echoed in the receipt.

use super::{AgentTextClip, DirectedTextField};
use crate::perception::{PerceptionElement, PerceptionRole};
use crate::synchronization::SynchronizationResult;

/// Read from the snapshot the action's completion already took after the settle (never an extra
/// round trip), so it exists only when that completion read Perception. A secure field is
/// recognized but never echoed. Trail reports the value and never compares it with the text it was
/// given: an input mask (CPF, phone, date) may format that text, so judging it is the caller's.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TypedFieldReading {
    /// The field's content, with a showing placeholder reported as empty. Absent for a secure
    /// field. Cut to `MAXIMUM_CHARACTERS` with a final `…` when longer (`clipped`).
    pub value: Option<String>,
    pub secure: bool,
    pub clipped: bool,
}

impl TypedFieldReading {
    /// Longest echo, in characters.
    pub const MAXIMUM_CHARACTERS: usize = 512;

    pub fn new(value: Option<String>, secure: bool, clipped: bool) -> Self {
        Self {
            value: value.filter(|_| !secure),
            secure,
            clipped: !secure && clipped,
        }
    }

    pub fn of(element: &PerceptionElement) -> Self {
        if element.role == PerceptionRole::SecureTextField {
            return Self::new(None, true, false);
        }
        // An empty field reports no value on some surfaces and its placeholder on others.
        let placeholder = element.placeholder.as_deref().filter(|p| !p.is_empty());
        let raw = if placeholder.is_some() && element.value.as_deref() == placeholder {
            ""
        } else {
            element.value.as_deref().unwrap_or("")
        };
        let (shown, clipped) = AgentTextClip::clip(raw, Self::MAXIMUM_CHARACTERS);
        Self::new(Some(shown.into_owned()), false, clipped)
    }

    /// Echo only the resolved editor from the completion's own post-action observation.
    pub fn read(
        field: &DirectedTextField,
        synchronization: Option<&SynchronizationResult>,
    ) -> Option<Self> {
        let snapshot = synchronization?.snapshot_after_settling()?;
        field.locate(snapshot).map(Self::of)
    }
}

/// A role that takes typed text.
pub fn is_text_entry(role: PerceptionRole) -> bool {
    matches!(
        role,
        PerceptionRole::TextField
            | PerceptionRole::SecureTextField
            | PerceptionRole::TextArea
            | PerceptionRole::SearchField
    )
}
