//! Whether an accessibility candidate is what an `ElementTarget` names.

use trail_runtime::{AgentTextClip, ElementTarget};

use super::{IosAccessibilityCandidate, IosAccessibilityFill, IosAccessibilityRoles};
use crate::text::{same, same_option};

pub struct IosAccessibilityCandidateMatching;

impl IosAccessibilityCandidateMatching {
    /// Whether `candidate` is what `target` names: the read-back of a field the Runtime grounded.
    pub fn matches(target: &ElementTarget, candidate: &IosAccessibilityCandidate) -> bool {
        let is = |text: Option<&str>, wanted: &str| text.is_some_and(|text| same(text, wanted));
        if let Some(identifier) = &target.accessibility_identifier
            && !is(candidate.identifier.as_deref(), identifier)
        {
            return false;
        }
        if let Some(label) = &target.label {
            // A text field's visible text is its content (or, empty, its placeholder), not its
            // label: "fill GRU 'Florianopolis - FLN'" names the field by what it shows. Text also
            // matches as the cut form the agent projection showed (`AgentTextClip`).
            let shown = AgentTextClip::matches(candidate.label.as_deref(), label)
                || is(candidate.identifier.as_deref(), label)
                || (IosAccessibilityFill::is_text_entry(candidate)
                    && !candidate.secure
                    && (AgentTextClip::matches(candidate.value.as_deref(), label)
                        || AgentTextClip::matches(candidate.placeholder.as_deref(), label)));
            if !shown {
                return false;
            }
        }
        if let Some(title) = &target.title
            && !same_option(candidate.label.as_deref(), Some(title))
        {
            return false;
        }
        if let Some(text) = &target.text
            && !(is(candidate.value.as_deref(), text)
                || is(candidate.label.as_deref(), text)
                || is(candidate.placeholder.as_deref(), text))
        {
            return false;
        }
        target.role.is_none_or(|role| {
            IosAccessibilityRoles::canonical(candidate.role.as_deref(), candidate.subrole.as_deref(), None) == role
        })
    }
}
