//! Resolves a semantic [`ElementTarget`] against a fresh snapshot.

use trail_base::{TrailError, TrailErrorCode, TrailResult};

use crate::input::{ElementTarget, ElementTargetSelectors};
use crate::perception::{PerceptionElement, PerceptionSnapshot};
use crate::text::{same, same_option};

#[derive(Debug, Clone, PartialEq)]
pub struct GroundedTarget {
    pub element: PerceptionElement,
    pub native_target: ElementTarget,
}

pub struct ElementTargetResolver;

fn is(field: &Option<String>, wanted: &str) -> bool {
    field.as_deref().is_some_and(|f| same(f, wanted))
}

impl ElementTargetResolver {
    pub fn resolve(
        target: &ElementTarget,
        snapshot: &PerceptionSnapshot,
    ) -> TrailResult<GroundedTarget> {
        let candidates = candidates(target, snapshot);
        let selected = match target.ordinal {
            Some(ordinal) => usize::try_from(ordinal)
                .ok()
                .and_then(|o| candidates.get(o))
                .copied()
                .ok_or_else(|| target_not_found(snapshot))?,
            None => {
                let &first = candidates
                    .first()
                    .ok_or_else(|| target_not_found(snapshot))?;
                if candidates.len() != 1 {
                    return Err(TrailError::new(
                        TrailErrorCode::TargetAmbiguous,
                        "The semantic target matched more than one live element.",
                    )
                    .detail("snapshotId", snapshot.snapshot_id.as_str())
                    .detail("candidateCount", candidates.len().to_string()));
                }
                first
            }
        };
        if !selected.enabled || selected.frame_in_screen_points.is_empty() {
            return Err(TrailError::new(
                TrailErrorCode::TargetNotActionable,
                "The live element is disabled or has a degenerate frame.",
            )
            .detail("snapshotId", snapshot.snapshot_id.as_str())
            .detail("elementId", selected.element_id.as_str())
            .detail("stableId", selected.stable_id.as_str()));
        }
        Ok(GroundedTarget {
            element: selected.clone(),
            native_target: native_target(selected, snapshot)?,
        })
    }
}

fn candidates<'a>(
    target: &ElementTarget,
    snapshot: &'a PerceptionSnapshot,
) -> Vec<&'a PerceptionElement> {
    if let Some(identifier) = &target.accessibility_identifier {
        let matches: Vec<_> = snapshot
            .elements
            .iter()
            .filter(|e| is(&e.accessibility_identifier, identifier) && refines(e, target, true))
            .collect();
        if !matches.is_empty() {
            return matches;
        }
    }
    if let Some(stable_id) = &target.stable_id {
        let matches: Vec<_> = snapshot
            .elements
            .iter()
            .filter(|e| e.stable_id == *stable_id)
            .collect();
        if !matches.is_empty() {
            return matches
                .into_iter()
                .filter(|e| refines(e, target, false))
                .collect();
        }
    }
    let named = target.label.is_some()
        || target.title.is_some()
        || target.text.is_some()
        || target.role.is_some();
    snapshot
        .elements
        .iter()
        .filter(|e| named && refines(e, target, false))
        .collect()
}

fn refines(element: &PerceptionElement, target: &ElementTarget, include_stable_id: bool) -> bool {
    let stable = !include_stable_id
        || target
            .stable_id
            .as_ref()
            .is_none_or(|id| element.stable_id == *id);
    stable
        && target.label.as_ref().is_none_or(|l| is(&element.label, l))
        && target.title.as_ref().is_none_or(|t| is(&element.title, t))
        && target.text.as_ref().is_none_or(|text| {
            [
                &element.label,
                &element.title,
                &element.value,
                &element.placeholder,
            ]
            .iter()
            .any(|f| is(f, text))
        })
        && target.role.is_none_or(|role| element.role == role)
}

fn native_target(
    element: &PerceptionElement,
    snapshot: &PerceptionSnapshot,
) -> TrailResult<ElementTarget> {
    let role = element.role;
    let peers = |matches: &dyn Fn(&PerceptionElement) -> bool| -> Vec<&PerceptionElement> {
        snapshot
            .elements
            .iter()
            .filter(|e| e.role == role && matches(e))
            .collect()
    };
    let mut selectors = ElementTargetSelectors {
        role: Some(role),
        ..ElementTargetSelectors::default()
    };
    let group = if let Some(identifier) = &element.accessibility_identifier {
        selectors.accessibility_identifier = Some(identifier.clone());
        peers(&|e| {
            same_option(e.accessibility_identifier.as_deref(), Some(identifier))
        })
    } else if let Some(label) = &element.label {
        selectors.label = Some(label.clone());
        peers(&|e| is(&e.label, label))
    } else if let Some(title) = &element.title {
        selectors.title = Some(title.clone());
        peers(&|e| is(&e.title, title))
    } else if let Some(value) = &element.value {
        selectors.text = Some(value.clone());
        peers(&|e| is(&e.value, value))
    } else {
        let group = peers(&|_| true);
        let ordinal = group.iter().position(|e| **e == *element).ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::Internal,
                "The grounded element left its snapshot.",
            )
        })?;
        selectors.ordinal = Some(ordinal as i64);
        return ElementTarget::new(selectors);
    };
    if group.len() > 1 {
        selectors.ordinal = group
            .iter()
            .position(|e| **e == *element)
            .map(|o| o as i64);
    }
    ElementTarget::new(selectors)
}

fn target_not_found(snapshot: &PerceptionSnapshot) -> TrailError {
    TrailError::new(
        TrailErrorCode::TargetNotFound,
        "The semantic target is absent from the fresh perception snapshot.",
    )
    .detail("snapshotId", snapshot.snapshot_id.as_str())
}
