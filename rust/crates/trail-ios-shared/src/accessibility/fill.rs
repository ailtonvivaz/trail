use trail_base::{TrailError, TrailErrorCode};
use trail_runtime::{ElementTarget, GroundedElement, PerceptionRole};

use super::{IosAccessibilityCandidate, IosAccessibilityRoles};
use crate::text::same;

fn is_text_entry_role(role: PerceptionRole) -> bool {
    matches!(
        role,
        PerceptionRole::TextField
            | PerceptionRole::SecureTextField
            | PerceptionRole::TextArea
            | PerceptionRole::SearchField
    )
}

pub struct IosAccessibilityFill;

impl IosAccessibilityFill {
    pub fn is_text_entry(candidate: &IosAccessibilityCandidate) -> bool {
        candidate.role.is_some()
            && (is_text_entry_role(IosAccessibilityRoles::canonical(
                candidate.role.as_deref(),
                candidate.subrole.as_deref(),
                None,
            )) || candidate.secure)
    }
}

/// A directed write requires one named editor. The system keyboard, a matching frame or a
/// successful tap alone cannot establish which object will receive the mutation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IosFieldEditor {
    pub identifier: String,
    pub role: PerceptionRole,
    containers: Vec<String>,
}

impl IosFieldEditor {
    pub fn new(target: &ElementTarget, grounding: &GroundedElement) -> Result<Self, TrailError> {
        let signature = &grounding.signature;
        let identifier = signature
            .accessibility_identifier
            .as_deref()
            .filter(|identifier| !identifier.is_empty())
            .filter(|identifier| {
                target.accessibility_identifier.as_deref().is_some_and(|wanted| same(wanted, identifier))
                    && target.ordinal.is_none()
                    && target.role.is_none_or(|role| role == signature.role)
                    && is_text_entry_role(signature.role)
                    && !grounding
                        .ancestors
                        .iter()
                        .any(|ancestor| matches!(ancestor.role, PerceptionRole::List | PerceptionRole::ListItem))
            })
            .ok_or_else(Self::unidentified)?;
        Ok(Self {
            identifier: identifier.to_owned(),
            role: signature.role,
            containers: grounding
                .ancestors
                .iter()
                .filter_map(|ancestor| ancestor.accessibility_identifier.clone())
                .collect(),
        })
    }

    pub fn matches_containers(&self, current: &[String]) -> bool {
        current.len() == self.containers.len() && current.iter().zip(&self.containers).all(|(a, b)| same(a, b))
    }

    pub fn matches(&self, candidate: &IosAccessibilityCandidate, traits: Option<u64>) -> bool {
        let current = if candidate.secure {
            PerceptionRole::SecureTextField
        } else {
            IosAccessibilityRoles::canonical(candidate.role.as_deref(), candidate.subrole.as_deref(), traits)
        };
        candidate.identifier.as_deref().is_some_and(|identifier| same(identifier, &self.identifier))
            && candidate.enabled == Some(true)
            && current == self.role
    }

    pub fn unidentified() -> TrailError {
        Self::unidentified_because(None)
    }

    /// `cause` names the check that never held while Trail waited for focus, so a refusal on an app
    /// nobody here can run still says where focus went.
    pub fn unidentified_because(cause: Option<IosFocusMiss>) -> TrailError {
        let error = TrailError::new(
            TrailErrorCode::TargetNotActionable,
            "Trail couldn’t verify which text field has focus. Check the field before typing.",
        )
        .detail("reason", "focus_not_acquired");
        match cause {
            Some(cause) => error.detail("cause", cause.as_str()),
            None => error,
        }
    }

    pub fn unsupported_insertion() -> TrailError {
        TrailError::new(
            TrailErrorCode::InputUnsupported,
            "Trail can’t insert text at the selection in this iOS field. Check the focus before typing.",
        )
        .detail("reason", "direct_insertion_unavailable")
    }

    pub fn unsupported() -> TrailError {
        TrailError::new(
            TrailErrorCode::InputUnsupported,
            "Trail can’t replace the text in this field directly. Check that the field is editable.",
        )
        .detail("reason", "direct_edit_unavailable")
    }

    pub fn uncertain() -> TrailError {
        TrailError::new(
            TrailErrorCode::ActionOutcomeUnknown,
            "The field may have changed. Check its value before trying again.",
        )
    }
}

/// Why the object holding keyboard focus was not proven to be the requested field. Structure only:
/// a code, never the app's text.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, thiserror::Error)]
#[error("{}", self.as_str())]
pub enum IosFocusMiss {
    /// The tree's front application is not the one the action names.
    OtherApplication,
    /// The tree was cut short, so a second holder could be missing from it.
    TreeTruncated,
    /// No text entry element holds focus.
    NoFocusHolder,
    /// More than one text entry element reports focus.
    SeveralFocusHolders,
    /// The requested identifier is on no element, or on more than one.
    IdentifierNotUnique,
    /// Focus is on a text entry element other than the requested field.
    FocusOnAnotherElement,
    /// The element holding focus belongs to another process than the application's.
    OtherProcess,
    /// The field sits in a list or a list row, where an identifier does not name one field.
    InsideList,
    /// The field's identified containers differ from the ones the target was resolved in.
    ContainersDiffer,
    /// The field now is another accessibility object than the one the target resolved to.
    ObjectChanged,
    /// The element at the field's point, before the tap, is not the requested field.
    PointOnAnotherElement,
    /// The field lost focus, or changed, while its value was being replaced.
    FocusLost,
}

impl IosFocusMiss {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::OtherApplication => "other_application",
            Self::TreeTruncated => "tree_truncated",
            Self::NoFocusHolder => "no_focus_holder",
            Self::SeveralFocusHolders => "several_focus_holders",
            Self::IdentifierNotUnique => "identifier_not_unique",
            Self::FocusOnAnotherElement => "focus_on_another_element",
            Self::OtherProcess => "other_process",
            Self::InsideList => "inside_list",
            Self::ContainersDiffer => "containers_differ",
            Self::ObjectChanged => "object_changed",
            Self::PointOnAnotherElement => "point_on_another_element",
            Self::FocusLost => "focus_lost",
        }
    }
}
