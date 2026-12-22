//! The one element resolver: what a query names in a snapshot is what input acts on.
//!
//! Order of the rules, each one from a measured failure:
//! 1. Matches in document order (the snapshot's preorder), so `index` means the n-th match the
//!    caller reads in the snapshot, never the n-th after a ranking it cannot see.
//! 2. Without `index`, several matches are narrowed to the ones on screen, then to the ones that
//!    act (a label usually names a control and its own text). Only a tie that survives both is
//!    `target_ambiguous`.
//! 3. The chosen element must be actionable here and now, and the refusal says why
//!    (`reason=target_not_hittable`, `cause=disabled|zero_size|no_activation_point|offscreen`), so
//!    a caller never gets `performed` for a tap that could not land nor an unexplained refusal.
//!
//! Only when the exact search finds nothing, text is compared trimmed, NFC and without case. A
//! tolerant match is acted on only when the same narrowing leaves one element; an index can confirm
//! it (`0`) but never choose among loose matches.

use std::collections::{HashMap, HashSet};

use trail_base::{TrailError, TrailErrorCode};

use super::*;
use crate::perception::{
    AgentPerceptionProjector, PerceptionElement, PerceptionRole, PerceptionSnapshot, Placement,
};
use crate::screen::{ScreenGeometry, ScreenPoint, ScreenRect};
use crate::synchronization::ObservationReference;
use crate::text::{is_blank_scalar, is_control_scalar, non_blank, same, trimmed};

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum ApplicationTarget {
    Foreground,
    Identifier(String),
}

impl ApplicationTarget {
    /// An application named by its identifier.
    pub fn identifier(identifier: impl Into<String>) -> Result<Self, TrailError> {
        let identifier = identifier.into();
        let valid = trimmed(&identifier) == identifier
            && !identifier.is_empty()
            && identifier.len() <= input_limits::MAXIMUM_APPLICATION_ID_BYTES
            && !identifier
                .chars()
                .any(|c| is_blank_scalar(c) || is_control_scalar(c));
        if !valid {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Application target requires a valid application identifier.",
            ));
        }
        Ok(Self::Identifier(identifier))
    }
}

/// The parts of an [`ElementQuery`], before validation.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash)]
pub struct ElementQueryFields {
    pub value: Option<String>,
    pub label: Option<String>,
    pub accessibility_identifier: Option<String>,
    pub role: Option<PerceptionRole>,
    pub index: Option<i64>,
    pub stable_id: Option<String>,
    pub element_reference: Option<String>,
    pub reference_screen: Option<ObservationReference>,
}

/// Public, deterministic description of an element. Platform identities never cross this seam.
///
/// Every field narrows the same set (logical AND), in document order: `accessibility_identifier`
/// (exact), `label` (exact accessibility label), `value` (free text: an exact identifier first,
/// else label, title, value or placeholder), `role`. `index` then picks the n-th match in document
/// order. A repeated identifier is told apart by adding `label`, `value` or `role`, so none of them
/// is an alternative to the identifier.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct ElementQuery {
    pub value: Option<String>,
    /// Matches the element's accessibility label only, never its value or identifier.
    pub label: Option<String>,
    pub accessibility_identifier: Option<String>,
    pub role: Option<PerceptionRole>,
    pub index: Option<i64>,
    /// The identity of one element a snapshot showed (`PerceptionElement::stable_id`). It names
    /// that element alone, whatever its text or identifier and however many look like it.
    pub stable_id: Option<String>,
    /// The reference as the caller wrote it (`e23`), kept to echo the query back; it selects
    /// nothing by itself, `stable_id` does.
    pub element_reference: Option<String>,
    /// Provenance of a resolved screen reference, checked against the acquired lease.
    pub reference_screen: Option<ObservationReference>,
}

impl ElementQuery {
    pub fn new(fields: ElementQueryFields) -> Result<Self, TrailError> {
        let ElementQueryFields {
            value,
            label,
            accessibility_identifier,
            role,
            index,
            stable_id,
            element_reference,
            reference_screen,
        } = fields;
        let invalid = |message: &str| TrailError::new(TrailErrorCode::InvalidArgument, message);
        if value.is_none()
            && label.is_none()
            && accessibility_identifier.is_none()
            && role.is_none()
            && stable_id.is_none()
        {
            return Err(invalid(
                "An element query requires a value, label, accessibility identifier, role, or \
                 element reference.",
            ));
        }
        for (field, text) in [
            ("stableID", &stable_id),
            ("value", &value),
            ("label", &label),
            ("accessibilityIdentifier", &accessibility_identifier),
        ] {
            let Some(text) = text else { continue };
            if text.is_empty()
                || text.len() > input_limits::MAXIMUM_SELECTOR_BYTES
                || text.chars().any(is_control_scalar)
            {
                return Err(invalid(
                    "Element query is empty, oversized, or contains control characters.",
                )
                .detail("field", field));
            }
        }
        if index.is_some_and(|i| i < 0) {
            return Err(invalid("Element query index must be zero or greater."));
        }
        Ok(Self {
            value,
            label,
            accessibility_identifier,
            role,
            index,
            stable_id,
            element_reference,
            reference_screen,
        })
    }

    /// The query as the caller wrote it, for messages: `value "Sa"`, `id "btn_x" role button`.
    pub fn summary(&self) -> String {
        let mut parts = Vec::new();
        if let Some(value) = &self.value {
            parts.push(format!("value \"{value}\""));
        }
        if let Some(label) = &self.label {
            parts.push(format!("label \"{label}\""));
        }
        if let Some(identifier) = &self.accessibility_identifier {
            parts.push(format!("id \"{identifier}\""));
        }
        if let Some(role) = self.role {
            parts.push(format!("role {}", role.as_str()));
        }
        if self.stable_id.is_some() {
            let reference = self.element_reference.as_deref().unwrap_or("reference");
            parts.push(format!("element {reference}"));
        }
        if let Some(index) = self.index {
            parts.push(format!("index {index}"));
        }
        parts.join(" ")
    }
}

/// Snapshot-bound identity used only while grounding one action inside the runtime.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ElementReference {
    pub snapshot_id: String,
    pub generation: u64,
    pub element_id: String,
    pub stable_id: String,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ResolvedElementQuery {
    pub reference: ElementReference,
    pub element: PerceptionElement,
    pub native_target: ElementTarget,
    /// What the platform needs to act on this exact element without resolving it again.
    pub grounding: GroundedElement,
    /// The element's exact text, or the tolerant fallback.
    pub matched_by: ElementMatchKind,
}

/// What one query selects in one snapshot, before any actionability check. Shared by input
/// grounding and by the element wait, so both pick the same element. Elements are positions in
/// `snapshot.elements`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Selection {
    /// `candidate_count` is non-zero when an index asked for more matches than there are.
    NotFound { candidate_count: usize },
    /// More than one element survives the narrowing. `matched_by` says which search left them.
    Ambiguous {
        candidate_count: usize,
        matched_by: ElementMatchKind,
    },
    Found {
        position: usize,
        candidate_count: usize,
        matched_by: ElementMatchKind,
    },
}

/// What the tap's covering rule says about an element (the element wait reads the same rule).
#[derive(Debug, Clone, PartialEq)]
pub struct TreeCoverage {
    /// The element a tap reaches: itself, or its container's hit area.
    pub target: usize,
    /// The description of what covers it.
    pub covered_by: Option<String>,
    pub forwarded_point: Option<ScreenPoint>,
}

/// Position of each element by id; the first wins.
pub(crate) fn positions_by_id(elements: &[PerceptionElement]) -> HashMap<&str, usize> {
    let mut positions = HashMap::with_capacity(elements.len());
    for (position, element) in elements.iter().enumerate() {
        positions
            .entry(element.element_id.as_str())
            .or_insert(position);
    }
    positions
}

/// Roles that do something when tapped. Unknown roles (`other`) are not proof of inertness, but
/// they never win a tie against a role that is known to act.
fn is_actionable_role(role: PerceptionRole) -> bool {
    use PerceptionRole::*;
    matches!(
        role,
        Button
            | TextField
            | SecureTextField
            | TextArea
            | SearchField
            | Switch
            | Slider
            | Link
            | Tab
            | Picker
            | MenuItem
            | Key
            | ListItem
    )
}

fn acts(element: &PerceptionElement) -> bool {
    element.enabled && is_actionable_role(element.role)
}

pub struct ElementQueryResolver;

impl ElementQueryResolver {
    pub fn select(query: &ElementQuery, snapshot: &PerceptionSnapshot) -> Selection {
        let (candidates, matched_by) = Self::candidates(query, snapshot);
        let candidate_count = candidates.len();
        let not_found = Selection::NotFound { candidate_count };
        if candidates.is_empty() {
            return not_found;
        }
        let found = |position| Selection::Found {
            position,
            candidate_count,
            matched_by,
        };
        if let Some(index) = query.index {
            if matched_by == ElementMatchKind::Exact {
                return usize::try_from(index)
                    .ok()
                    .and_then(|i| candidates.get(i))
                    .map_or(not_found, |&p| found(p));
            }
            if index != 0 {
                return not_found;
            }
        }
        if candidate_count == 1 {
            return found(candidates[0]);
        }
        let on_screen: Vec<usize> = candidates
            .iter()
            .copied()
            .filter(|&p| {
                Self::is_on_screen(&snapshot.elements[p], &snapshot.geometry)
                    && !has_empty_ancestor(p, snapshot)
            })
            .collect();
        let pool = if on_screen.is_empty() {
            candidates
        } else {
            on_screen
        };
        if pool.len() == 1 {
            return found(pool[0]);
        }
        let acting: Vec<usize> = pool
            .iter()
            .copied()
            .filter(|&p| acts(&snapshot.elements[p]))
            .collect();
        let acting = same_drawing(outermost(acting, snapshot), snapshot);
        if acting.len() == 1 {
            return found(acting[0]);
        }
        if acting.len() > 1 {
            let uncovered: Vec<usize> = acting
                .iter()
                .copied()
                .filter(|&p| uncovered_target(p, snapshot).is_ok())
                .collect();
            if uncovered.len() == 1 {
                return found(uncovered[0]);
            }
            return Selection::Ambiguous {
                candidate_count: if uncovered.is_empty() {
                    acting.len()
                } else {
                    uncovered.len()
                },
                matched_by,
            };
        }
        // Nothing declares an action: a control drawn as plain containers and text. The query still
        // names one thing when every match but the outermost sits inside it.
        let pool_count = pool.len();
        let outer = same_drawing(outermost(pool, snapshot), snapshot);
        if outer.len() == 1 {
            return found(outer[0]);
        }
        Selection::Ambiguous {
            candidate_count: pool_count,
            matched_by,
        }
    }

    /// Who draws the system surface over the app, when the snapshot has one: the `system_owner` of
    /// its last (frontmost) window. The one rule behind `system_overlay_present` on a tap and the
    /// `systemOverlay` state of an element wait. Structural: the window says it, never its text.
    pub fn system_overlay_owner(snapshot: &PerceptionSnapshot) -> Option<&str> {
        snapshot
            .elements
            .iter()
            .rev()
            .find(|e| e.role == PerceptionRole::Window && e.system_owner.is_some())
            .and_then(|e| e.system_owner.as_deref())
    }

    /// Resolves `query` to the one element input would act on, or says why there is none.
    pub fn resolve(
        query: &ElementQuery,
        snapshot: &PerceptionSnapshot,
    ) -> Result<ResolvedElementQuery, TrailError> {
        let (selected, matched_by) = match Self::select(query, snapshot) {
            Selection::NotFound { candidate_count } => {
                // A system surface over the app (its window carries `system_owner`) hides the app:
                // a target that is not among the surface's own elements cannot be reached until the
                // agent acts on the surface, which it reads and targets like any other element.
                if candidate_count == 0
                    && let Some(owner) = Self::system_overlay_owner(snapshot)
                {
                    return Err(TrailError::new(
                        TrailErrorCode::SystemOverlayPresent,
                        format!(
                            "A system surface from {owner} covers the app, so the element cannot \
                             be reached. Its elements are in the snapshot: act on one of them \
                             first."
                        ),
                    )
                    .detail("snapshotId", snapshot.snapshot_id.as_str())
                    .detail("systemOwner", owner));
                }
                return Err(Self::not_found(query, snapshot, candidate_count));
            }
            Selection::Ambiguous {
                candidate_count,
                matched_by: ElementMatchKind::Tolerant,
            } => {
                return Err(ambiguous_tolerant_match(
                    candidate_count,
                    &[("snapshotId", &snapshot.snapshot_id)],
                ));
            }
            Selection::Ambiguous {
                candidate_count, ..
            } => {
                return Err(TrailError::new(
                    TrailErrorCode::TargetAmbiguous,
                    "The element query matched more than one element that can act. Add an index, a \
                     label, a role, or an accessibility identifier.",
                )
                .detail("snapshotId", snapshot.snapshot_id.as_str())
                .detail("candidateCount", candidate_count.to_string())
                .detail("matchedBy", ElementMatchKind::Exact.as_str()));
            }
            Selection::Found {
                position,
                matched_by,
                ..
            } => (position, matched_by),
        };
        require_actionable(selected, snapshot)?;
        let (target, forwarded_point) = uncovered_target(selected, snapshot)?;
        if target != selected {
            require_actionable(target, snapshot)?;
        }
        let element = &snapshot.elements[target];
        Ok(ResolvedElementQuery {
            reference: ElementReference {
                snapshot_id: snapshot.snapshot_id.clone(),
                generation: snapshot.generation,
                element_id: element.element_id.clone(),
                stable_id: element.stable_id.clone(),
            },
            element: element.clone(),
            native_target: query_native_target(target, snapshot)?,
            grounding: Self::grounding(target, snapshot, Some(selected), forwarded_point),
            matched_by,
        })
    }

    pub fn tree_coverage(position: usize, snapshot: &PerceptionSnapshot) -> TreeCoverage {
        match uncovered_target(position, snapshot) {
            Ok((target, forwarded_point)) => TreeCoverage {
                target,
                covered_by: None,
                forwarded_point,
            },
            Err(error) => TreeCoverage {
                target: position,
                covered_by: Some(
                    error
                        .detail_value("cause")
                        .unwrap_or_else(|| error.code.as_str())
                        .to_owned(),
                ),
                forwarded_point: None,
            },
        }
    }

    /// Candidates (positions) in document order, and which search found them. Each present field
    /// narrows the set. The tolerant search runs only when the exact one found nothing and the
    /// query names text (`label` or `value`); identifiers always compare exactly.
    pub fn candidates(
        query: &ElementQuery,
        snapshot: &PerceptionSnapshot,
    ) -> (Vec<usize>, ElementMatchKind) {
        // Exact text matches whole, or as the cut form the agent projection showed
        // (`AgentTextClip`): a long label copied from a snapshot must still find its element.
        let exact = narrow(query, snapshot, exact_match, AgentTextClip::matches);
        if !exact.is_empty() || (query.label.is_none() && query.value.is_none()) {
            return (exact, ElementMatchKind::Exact);
        }
        (
            narrow(query, snapshot, tolerant_match, tolerant_match),
            ElementMatchKind::Tolerant,
        )
    }

    /// The projection's rule (`placement`), on the point the tap touches: the activation point when
    /// the element gives one, else its center. A tolerance past the edge would let a tap aim off the
    /// screen.
    pub fn is_on_screen(element: &PerceptionElement, geometry: &ScreenGeometry) -> bool {
        let viewport = &geometry.viewport_in_screen_points;
        AgentPerceptionProjector::placement(&element.frame_in_screen_points, viewport)
            == Placement::OnScreen
            && element
                .activation_point_in_screen_points
                .is_none_or(|point| {
                    AgentPerceptionProjector::point_placement(point, viewport)
                        == Placement::OnScreen
                })
    }

    /// The coverage items of a snapshot: the system keyboard (every element of it, by identity: the
    /// container, its keys, loose keys from the host source, the globe row) and a bar of sibling
    /// tabs cover as one piece, so a refusal names the keyboard or the tab bar, never a key or
    /// suggestion. Bars of fixed chrome cover with their whole frame.
    pub fn coverage_items(snapshot: &PerceptionSnapshot) -> Vec<CoverageItem> {
        let elements = &snapshot.elements;
        let positions = positions_by_id(elements);
        let parent_of = |element: &PerceptionElement| {
            element
                .parent_element_id
                .as_deref()
                .and_then(|id| positions.get(id).copied())
        };
        let items = elements
            .iter()
            .map(|e| {
                CoverageItem::new(
                    Some(e.frame_in_screen_points),
                    e.activation_point_in_screen_points,
                    e.depth,
                    acts(e),
                )
            })
            .collect();
        let tab_parent: Vec<Option<usize>> = elements
            .iter()
            .map(|e| {
                (e.role == PerceptionRole::Tab)
                    .then(|| parent_of(e))
                    .flatten()
            })
            .collect();
        let parents: Vec<Option<usize>> = elements.iter().map(parent_of).collect();
        CoverageRule::joining_keyboard(
            CoverageRule::marking_bars(
                CoverageRule::joining_tab_bars(items, &tab_parent, &parents),
                &snapshot.geometry.viewport_in_screen_points,
            ),
            &AgentPerceptionProjector::keyboard_members(elements),
        )
    }

    /// What is drawn over each control's activation point, by element id: "keyboard", "tab bar", or
    /// the cover's name. The tap's `covered` refusal reads the same rule; a covered control is not
    /// tappable until the cover moves.
    pub fn covers(
        snapshot: &PerceptionSnapshot,
        element_ids: &HashSet<&str>,
    ) -> HashMap<String, String> {
        let items = Self::coverage_items(snapshot);
        let structure = CoverageStructure::new(&items);
        let mut result = HashMap::new();
        for (position, element) in snapshot.elements.iter().enumerate() {
            if !acts(element) || !element_ids.contains(element.element_id.as_str()) {
                continue;
            }
            if let Some(cover) = CoverageRule::covering_index(position, &items, &structure, None) {
                let surface = cover_surface(&items, cover, &structure);
                result.insert(
                    element.element_id.clone(),
                    cover_name(surface, &snapshot.elements[cover]),
                );
            }
        }
        result
    }

    /// The grounding of the element at `position`. When the touch was forwarded from `selected`
    /// (at `forwarded_point`), a hit on the selected element is the target too.
    pub fn grounding(
        position: usize,
        snapshot: &PerceptionSnapshot,
        selected: Option<usize>,
        forwarded_point: Option<ScreenPoint>,
    ) -> GroundedElement {
        let elements = &snapshot.elements;
        let element = &elements[position];
        let signature = ElementSignature::from(element);
        let mut ancestors = Vec::new();
        let mut accessibility_hint = element.accessibility_hint.clone();
        let mut current_depth = element.depth;
        for candidate in elements[..position].iter().rev() {
            if candidate.depth >= current_depth {
                continue;
            }
            current_depth = candidate.depth;
            if !matches!(
                candidate.role,
                PerceptionRole::Application | PerceptionRole::Window
            ) {
                ancestors.push(ElementSignature::from(candidate));
            }
        }
        let end = elements[position + 1..]
            .iter()
            .position(|e| e.depth <= element.depth)
            .map_or(elements.len(), |offset| position + 1 + offset);
        let mut descendants: Vec<ElementSignature> = elements[position + 1..end]
            .iter()
            .map(ElementSignature::from)
            .collect();
        if let Some(hint) = &accessibility_hint {
            // If the tree already reports the text independently at this location, it is ambiguous
            // with the hit. Do not attribute it to the button's folded content.
            let competing = elements[..position]
                .iter()
                .chain(&elements[end..])
                .any(|e| hint.matches(&ElementSignature::from(e), &signature));
            if competing {
                accessibility_hint = None;
            }
        }
        if forwarded_point.is_some()
            && let Some(selected) = selected.filter(|&s| s != position)
        {
            descendants.push(ElementSignature::from(&elements[selected]));
        }
        GroundedElement {
            element_id: element.element_id.clone(),
            signature,
            activation_point_in_screen_points: forwarded_point
                .or(element.activation_point_in_screen_points),
            enabled: element.enabled,
            focused: element.focused,
            placeholder: element.placeholder.clone(),
            descendants,
            ancestors,
            keyboard_shown: Self::keyboard_shown(snapshot),
            accessibility_hint,
        }
    }

    /// See [`GroundedElement::keyboard_shown`].
    pub fn keyboard_shown(snapshot: &PerceptionSnapshot) -> Option<bool> {
        if snapshot
            .elements
            .iter()
            .any(|e| matches!(e.role, PerceptionRole::Key | PerceptionRole::Keyboard))
        {
            return Some(true);
        }
        (!snapshot.truncated && snapshot.omitted_element_count == 0).then_some(false)
    }

    /// The refusal names the query it looked for: a caller who swapped two arguments (`fill`
    /// takes the text before the element) sees which one was taken for the element.
    fn not_found(
        query: &ElementQuery,
        snapshot: &PerceptionSnapshot,
        candidate_count: usize,
    ) -> TrailError {
        if query.stable_id.is_some() && candidate_count == 0 {
            // An element reference names one element of one screen: the element is not on this one.
            return TrailError::new(
                TrailErrorCode::TargetNotFound,
                "The referenced element is not on the screen any more: the screen changed since the \
                 snapshot that numbered it. Read the snapshot again and use its references.",
            )
            .detail("snapshotId", snapshot.snapshot_id.as_str())
            .detail("reason", "stale_ref");
        }
        let mut message = if candidate_count == 0 {
            format!(
                "No element matches {} in the fresh perception snapshot.",
                query.summary()
            )
        } else {
            format!(
                "{} matched {candidate_count} element(s), fewer than the requested index.",
                query.summary()
            )
        };
        // iOS leaves out of the accessibility tree what the keyboard hides (measured: the fields
        // and buttons behind it are gone, not reported as covered), so with the keyboard up a
        // missing element may just be under it.
        let keyboard_up = AgentPerceptionProjector::keyboard_visible(snapshot) == Some(true);
        if keyboard_up {
            message.push_str(
                " The keyboard is up and what sits behind it can be missing from the snapshot: \
                 dismiss the keyboard, or scroll the element above it, then ask again.",
            );
        }
        let error = TrailError::new(TrailErrorCode::TargetNotFound, message)
            .detail("snapshotId", snapshot.snapshot_id.as_str())
            .detail("candidateCount", candidate_count.to_string())
            .detail("query", query.summary());
        if keyboard_up {
            error.detail("keyboardVisible", "true")
        } else {
            error
        }
    }
}

fn narrow(
    query: &ElementQuery,
    snapshot: &PerceptionSnapshot,
    label_matches: fn(Option<&str>, &str) -> bool,
    text_matches: fn(Option<&str>, &str) -> bool,
) -> Vec<usize> {
    let elements = &snapshot.elements;
    let mut pool: Vec<usize> = (0..elements.len()).collect();
    if let Some(stable_id) = &query.stable_id {
        pool.retain(|&p| elements[p].stable_id == *stable_id);
    }
    if let Some(role) = query.role {
        pool.retain(|&p| elements[p].role == role);
    }
    if let Some(identifier) = &query.accessibility_identifier {
        pool.retain(|&p| exact_match(elements[p].accessibility_identifier.as_deref(), identifier));
    }
    if let Some(label) = &query.label {
        pool.retain(|&p| label_matches(elements[p].label.as_deref(), label));
    }
    if let Some(value) = &query.value {
        // Free text names an identifier first; with an explicit identifier it can only narrow by
        // what the element shows.
        if query.accessibility_identifier.is_none() {
            let identifiers: Vec<usize> = pool
                .iter()
                .copied()
                .filter(|&p| exact_match(elements[p].accessibility_identifier.as_deref(), value))
                .collect();
            if !identifiers.is_empty() {
                return identifiers;
            }
        }
        pool.retain(|&p| {
            let element = &elements[p];
            [
                &element.label,
                &element.title,
                &element.value,
                &element.placeholder,
            ]
            .iter()
            .any(|field| text_matches(field.as_deref(), value))
        });
    }
    pool
}

/// Collapses candidates that are one thing drawn twice: same role, same name and almost the same
/// frame (a heading repeated by a toolkit as two sibling nodes). The first in tree order stays.
/// Candidates that differ in role, name or place are left alone, so a real ambiguity still is one.
fn same_drawing(candidates: Vec<usize>, snapshot: &PerceptionSnapshot) -> Vec<usize> {
    if candidates.len() <= 1 {
        return candidates;
    }
    let first = &snapshot.elements[candidates[0]];
    let name = first.label.as_deref().map_or("", trimmed);
    if name.is_empty() {
        return candidates;
    }
    let all_same = candidates.iter().all(|&p| {
        let candidate = &snapshot.elements[p];
        candidate.role == first.role
            && candidate
                .label
                .as_deref()
                .is_some_and(|l| same(trimmed(l), name))
            && overlap_ratio(
                &candidate.frame_in_screen_points,
                &first.frame_in_screen_points,
            ) >= 0.9
    });
    if all_same {
        vec![candidates[0]]
    } else {
        candidates
    }
}

/// Intersection area over the smaller frame's area; 0 when either is empty.
fn overlap_ratio(a: &ScreenRect, b: &ScreenRect) -> f64 {
    if a.is_empty() || b.is_empty() {
        return 0.0;
    }
    let width = (a.x + a.width).min(b.x + b.width) - a.x.max(b.x);
    let height = (a.y + a.height).min(b.y + b.height) - a.y.max(b.y);
    if !(width > 0.0 && height > 0.0) {
        return 0.0;
    }
    (width * height) / (a.width * a.height).min(b.width * b.height)
}

/// Drops every candidate that sits inside another candidate. A control and the text it draws carry
/// the same name (a button "Sign in" holding the text "Sign in"): the query names one thing, and a
/// tap on either lands on the control.
fn outermost(candidates: Vec<usize>, snapshot: &PerceptionSnapshot) -> Vec<usize> {
    if candidates.len() <= 1 {
        return candidates;
    }
    let elements = &snapshot.elements;
    let inside = |inner: usize, outer: usize| {
        outer < inner
            && !elements[outer + 1..=inner]
                .iter()
                .any(|e| e.depth <= elements[outer].depth)
    };
    candidates
        .iter()
        .copied()
        .filter(|&c| !candidates.iter().any(|&o| o != c && inside(c, o)))
        .collect()
}

/// Whether any non-root ancestor has a zero-width or zero-height frame (for example a collapsed
/// accordion container whose hidden children still report their unclipped frames).
fn has_empty_ancestor(position: usize, snapshot: &PerceptionSnapshot) -> bool {
    let mut current_depth = snapshot.elements[position].depth;
    for candidate in snapshot.elements[..position].iter().rev() {
        if candidate.depth >= current_depth {
            continue;
        }
        current_depth = candidate.depth;
        if matches!(
            candidate.role,
            PerceptionRole::Application | PerceptionRole::Window
        ) {
            continue;
        }
        if candidate.frame_in_screen_points.is_empty() {
            return true;
        }
    }
    false
}

fn require_actionable(position: usize, snapshot: &PerceptionSnapshot) -> Result<(), TrailError> {
    let element = &snapshot.elements[position];
    let refuse = |message: String, cause: &str| {
        TrailError::new(TrailErrorCode::TargetNotActionable, message)
            .detail("snapshotId", snapshot.snapshot_id.as_str())
            .detail("elementId", element.element_id.as_str())
            .detail("reason", tap_refusal_reason::NOT_HITTABLE)
            .detail("cause", cause)
    };
    if !element.enabled {
        return Err(refuse(
            "The element is disabled, so a tap would do nothing.".to_owned(),
            "disabled",
        ));
    }
    let frame = element.frame_in_screen_points;
    let viewport = snapshot.geometry.viewport_in_screen_points;
    if frame.is_empty() || !(viewport.width > 0.0 && viewport.height > 0.0) {
        let cause = if frame.is_empty() {
            "zero_size"
        } else {
            "no_activation_point"
        };
        return Err(refuse(
            "The element has no frame on screen, so there is no point to activate it.".to_owned(),
            cause,
        ));
    }
    if ElementQueryResolver::is_on_screen(element, &snapshot.geometry) {
        return Ok(());
    }
    let center = frame.center();
    let x = (center.x - viewport.x) / viewport.width;
    let y = (center.y - viewport.y) / viewport.height;
    Err(refuse(
        format!(
            "The element is off screen (centre at x={x:.3}, y={y:.3}); scroll it into view first."
        ),
        "offscreen",
    )
    .detail("x", format!("{x:.3}"))
    .detail("y", format!("{y:.3}")))
}

/// The element a tap on `position` reaches: the element itself, or the hit area drawn over it inside
/// its own container (a card whose text sits under the card's clickable surface, as Compose draws a
/// `clickable` card on Android). Anything else drawn over it refuses.
///
/// An element drawn later in the tree (preorder is back-to-front: a tab bar, an overlay, the
/// keyboard come after the content) whose frame holds the target's activation point takes the
/// touch. The platform hit-test does not always see it: on iOS the accessibility hit-test answers
/// the cell under a SwiftUI overlay while the touch reaches the overlay (measured on the sample
/// Hit-test fixture). Only elements that act count, so a transparent container listed late cannot
/// block a tap.
fn uncovered_target(
    position: usize,
    snapshot: &PerceptionSnapshot,
) -> Result<(usize, Option<ScreenPoint>), TrailError> {
    let Some((cover, error)) = find_cover(position, snapshot, None) else {
        return Ok((position, None));
    };
    let element = &snapshot.elements[position];
    if (acts(element) && !is_nameless_wrapper(element)) || !is_hit_area(cover, position, snapshot) {
        return Err(error);
    }
    let forwarded = forwarded_touch_point(element, &snapshot.elements[cover]);
    match find_cover(cover, snapshot, forwarded) {
        Some((_, error)) => Err(error),
        None => Ok((cover, forwarded)),
    }
}

/// A control with no name of its own (no label, title or value): a wrapper an app gives an
/// identifier to while the real, named control is drawn over it inside the same container (a React
/// Native select: `inpt_origin` under the "Origem" button). Tapping it reaches that control, so the
/// tap is forwarded to it like to any hit area.
fn is_nameless_wrapper(element: &PerceptionElement) -> bool {
    // A field is what a person types into: what is drawn over it (the keyboard, a key, a
    // suggestion) is not the control it stands for.
    use PerceptionRole::{SearchField, SecureTextField, TextField};
    !matches!(element.role, TextField | SecureTextField | SearchField)
        && [&element.label, &element.title, &element.value]
            .iter()
            .all(|t| t.as_deref().and_then(non_blank).is_none())
}

/// A single hit area can span several regions of a control. If its point falls outside the region
/// the query named, tap through the hit area at the named region's point instead.
fn forwarded_touch_point(
    element: &PerceptionElement,
    hit_area: &PerceptionElement,
) -> Option<ScreenPoint> {
    let frame = element.frame_in_screen_points;
    let point = hit_area
        .activation_point_in_screen_points
        .unwrap_or_else(|| hit_area.frame_in_screen_points.center());
    let outside = point.x < frame.x
        || point.x >= frame.x + frame.width
        || point.y < frame.y
        || point.y >= frame.y + frame.height;
    outside.then(|| {
        element
            .activation_point_in_screen_points
            .unwrap_or_else(|| frame.center())
    })
}

/// `cover` holds all of the element and lives in the subtree of the element's container: it is that
/// container's surface to touch, not something laid over it from elsewhere (a tab bar, an overlay,
/// a sheet).
fn is_hit_area(cover: usize, position: usize, snapshot: &PerceptionSnapshot) -> bool {
    let elements = &snapshot.elements;
    let depth = elements[position].depth;
    let Some(parent) = elements[..position].iter().rposition(|e| e.depth < depth) else {
        return false;
    };
    let parent_depth = elements[parent].depth;
    if cover <= parent
        || elements[parent + 1..=cover]
            .iter()
            .any(|e| e.depth <= parent_depth)
    {
        return false;
    }
    let inner = elements[position].frame_in_screen_points;
    let outer = elements[cover].frame_in_screen_points;
    inner.x >= outer.x
        && inner.y >= outer.y
        && inner.x + inner.width <= outer.x + outer.width
        && inner.y + inner.height <= outer.y + outer.height
}

/// "keyboard" or "tab bar" when the cover is one of those surfaces, or the bar that holds a tab
/// bar's tabs.
fn cover_surface(
    items: &[CoverageItem],
    index: usize,
    structure: &CoverageStructure,
) -> Option<&'static str> {
    match items[index].surface {
        Some(KEYBOARD_SURFACE) => Some("keyboard"),
        // Only tab bars number surfaces from zero; a member may report `button`.
        Some(_) => Some("tab bar"),
        None => (items[index].bar
            && CoverageRule::surface_in_subtree(index, items, structure).is_some())
        .then_some("tab bar"),
    }
}

fn cover_name(surface: Option<&str>, element: &PerceptionElement) -> String {
    surface
        .or(element.label.as_deref())
        .or(element.accessibility_identifier.as_deref())
        .unwrap_or_else(|| element.role.as_str())
        .to_owned()
}

/// The position of what covers `position` and the refusal that says so.
fn find_cover(
    position: usize,
    snapshot: &PerceptionSnapshot,
    point: Option<ScreenPoint>,
) -> Option<(usize, TrailError)> {
    let element = &snapshot.elements[position];
    let items = ElementQueryResolver::coverage_items(snapshot);
    let structure = CoverageStructure::new(&items);
    let index = CoverageRule::covering_index(position, &items, &structure, point)?;
    let later = &snapshot.elements[index];
    let surface = cover_surface(&items, index, &structure);
    let cover = cover_name(surface, later);
    let message = match surface {
        Some(surface) => {
            let advice = if surface == "keyboard" {
                "Dismiss the keyboard or scroll the element above it"
            } else {
                "Scroll the element above the tab bar"
            };
            format!(
                "The {surface} is drawn over the element at the point that would activate it, so \
                 the tap would land on it instead. {advice}, then ask again."
            )
        }
        None => format!(
            "\"{cover}\" is drawn over the element at the point that would activate it, so the tap \
             would land on it instead. Scroll the element into the clear or dismiss what covers \
             it, then ask again."
        ),
    };
    let error = TrailError::new(TrailErrorCode::TargetNotActionable, message)
        .detail("snapshotId", snapshot.snapshot_id.as_str())
        .detail("elementId", element.element_id.as_str())
        .detail("reason", tap_refusal_reason::COVERED)
        .detail("cause", cover)
        .detail("coveringElementId", later.element_id.as_str());
    Some((index, error))
}

fn query_native_target(
    position: usize,
    snapshot: &PerceptionSnapshot,
) -> Result<ElementTarget, TrailError> {
    let elements = &snapshot.elements;
    let element = &elements[position];
    let role = element.role;
    let peers = |matches: &dyn Fn(&PerceptionElement) -> bool| {
        let peers: Vec<usize> = (0..elements.len())
            .filter(|&p| elements[p].role == role && matches(&elements[p]))
            .collect();
        let offset = peers.iter().position(|&p| p == position).ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::Internal,
                "The resolved element left its snapshot.",
            )
        })?;
        Ok::<_, TrailError>((offset, peers.len()))
    };
    let mut target = ElementTargetSelectors {
        role: Some(role),
        ..ElementTargetSelectors::default()
    };
    let (offset, count) = if let Some(identifier) = &element.accessibility_identifier {
        target.accessibility_identifier = Some(identifier.clone());
        peers(&|e| exact_match(e.accessibility_identifier.as_deref(), identifier))?
    } else if let Some(label) = &element.label {
        target.label = Some(label.clone());
        peers(&|e| exact_match(e.label.as_deref(), label))?
    } else if let Some(title) = &element.title {
        target.title = Some(title.clone());
        peers(&|e| exact_match(e.title.as_deref(), title))?
    } else if let Some(value) = element.value.as_ref().or(element.placeholder.as_ref()) {
        target.text = Some(value.clone());
        peers(&|e| {
            exact_match(e.value.as_deref(), value) || exact_match(e.placeholder.as_deref(), value)
        })?
    } else {
        let (offset, _) = peers(&|_| true)?;
        target.ordinal = Some(offset as i64);
        return ElementTarget::new(target);
    };
    target.ordinal = (count > 1).then_some(offset as i64);
    ElementTarget::new(target)
}
