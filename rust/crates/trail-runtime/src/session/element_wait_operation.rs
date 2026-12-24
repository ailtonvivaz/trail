//! The element an element wait reads, and the platform hit-test it asks.

use async_trait::async_trait;
use trail_base::TrailResult;

use super::DeviceSessionConnection;
use crate::input::{ElementQuery, ElementQueryResolver, GroundedElement, Selection};
use crate::perception::PerceptionSnapshot;
use crate::synchronization::{
    ElementCoverage, ElementSighting, ElementSightingSelection, ElementWaitElement, ElementWaitEvaluator,
};
use crate::text::has_text;

/// A narrow platform capability for the element wait. The element itself is read on Perception
/// with the tap's resolver; this only answers the platform hit-test the tap also asks. A
/// connection that does not offer it leaves "covered" to the tree.
#[async_trait]
pub trait ElementObservationConnection: DeviceSessionConnection {
    /// What answers a hit-test at the element's activation point. `None` when this surface cannot
    /// tell; never a guess.
    async fn element_coverage(&self, grounding: &GroundedElement) -> TrailResult<Option<ElementCoverage>>;
}

impl ElementSighting {
    /// The queried element in a Perception snapshot, chosen by `ElementQueryResolver`, the
    /// resolver that grounds element input on this tree.
    pub fn perception(query: &ElementQuery, snapshot: &PerceptionSnapshot) -> Self {
        let viewport = &snapshot.geometry.viewport_in_screen_points;
        let (candidates, _) = ElementQueryResolver::candidates(query, snapshot);
        let on_screen = candidates
            .iter()
            .filter(|&&c| {
                let frame = &snapshot.elements[c].frame_in_screen_points;
                ElementWaitEvaluator::meets_viewport(frame, viewport)
            })
            .count();
        match ElementQueryResolver::select(query, snapshot) {
            Selection::NotFound { candidate_count } => Self {
                // Same condition as the tap: nothing matched at all (an index past the matches is
                // a plain miss).
                system_overlay_owner: (candidate_count == 0)
                    .then(|| ElementQueryResolver::system_overlay_owner(snapshot))
                    .flatten()
                    .map(str::to_owned),
                ..Self::new(ElementSightingSelection::NotFound, None, on_screen)
            },
            Selection::Ambiguous { candidate_count, matched_by } => {
                Self::new(ElementSightingSelection::Ambiguous { candidate_count }, Some(matched_by), on_screen)
            }
            Selection::Found { position, candidate_count, matched_by } => {
                let coverage = ElementQueryResolver::tree_coverage(position, snapshot);
                let element = &snapshot.elements[coverage.target];
                // The touch is the hit area's; the words are those of the element the query names. A
                // Compose card draws a button with no text over its text.
                let queried = &snapshot.elements[position];
                let has_words = [&queried.label, &queried.title, &queried.value].iter().any(|t| has_text(t.as_deref()));
                let words = if has_words { queried } else { element };
                let frame = element.frame_in_screen_points;
                let visible = ElementWaitEvaluator::meets_viewport(&frame, viewport);
                let grounding = ElementQueryResolver::grounding(
                    coverage.target,
                    snapshot,
                    Some(position),
                    coverage.forwarded_point,
                );
                let selection = ElementSightingSelection::Found {
                    element: Box::new(ElementWaitElement {
                        accessibility_identifier: element.accessibility_identifier.clone(),
                        label: words.label.clone(),
                        title: words.title.clone(),
                        value: words.value.clone(),
                        role: Some(element.role),
                        frame_in_screen_points: Some(frame),
                        enabled: Some(element.enabled),
                        on_screen: visible,
                        activation_point: visible
                            .then(|| ElementWaitEvaluator::normalized_point(coverage.forwarded_point, &frame, viewport))
                            .flatten(),
                    }),
                    candidate_count,
                };
                Self {
                    grounding: Some(Box::new(grounding)),
                    tree_covered_by: coverage.covered_by,
                    ..Self::new(selection, Some(matched_by), on_screen)
                }
            }
        }
    }
}
