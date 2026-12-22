//! What an element wait waits for, what each read saw, and the pure judgement of one read against
//! a condition. The wait loop owns time; this owns meaning.

use trail_base::{TrailError, TrailErrorCode, TrailResult};

pub use trail_api::{ElementWaitState, ElementWaitUntil};

use crate::input::{
    ElementMatchKind, ElementQuery, GroundedElement, NormalizedPoint, input_limits, match_fields,
};
use crate::perception::PerceptionRole;
use crate::screen::{ScreenPoint, ScreenRect};
use crate::text::is_control_scalar;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct ElementWaitCondition {
    pub query: ElementQuery,
    pub until: ElementWaitUntil,
    /// The text `hasText` waits for. Absent for every other condition.
    pub text: Option<String>,
}

impl ElementWaitCondition {
    pub fn new(
        query: ElementQuery,
        until: ElementWaitUntil,
        text: Option<String>,
    ) -> TrailResult<Self> {
        let invalid = |message| Err(TrailError::new(TrailErrorCode::InvalidArgument, message));
        if until == ElementWaitUntil::HasText {
            let valid = text.as_ref().is_some_and(|t| {
                !t.is_empty()
                    && t.len() <= input_limits::MAXIMUM_SELECTOR_BYTES
                    && !t.chars().any(is_control_scalar)
            });
            if !valid {
                return invalid(
                    "An element wait for text needs a non-empty text without control characters.",
                );
            }
        } else if text.is_some() {
            return invalid("`text` only applies to an element wait until hasText.");
        }
        Ok(Self { query, until, text })
    }
}

/// The element as one read saw it, reduced to what the wait reports. Platform identities never
/// cross this seam.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct ElementWaitElement {
    pub accessibility_identifier: Option<String>,
    pub label: Option<String>,
    pub title: Option<String>,
    pub value: Option<String>,
    pub role: Option<PerceptionRole>,
    pub frame_in_screen_points: Option<ScreenRect>,
    /// `None` when the surface does not say.
    pub enabled: Option<bool>,
    pub on_screen: bool,
    /// Where a tap would land, normalized. The hit-test asks what sits here.
    pub activation_point: Option<NormalizedPoint>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum ElementSightingSelection {
    NotFound,
    Ambiguous {
        candidate_count: usize,
    },
    Found {
        element: Box<ElementWaitElement>,
        candidate_count: usize,
    },
}

/// One read of the queried element on the surface that resolves the tap.
#[derive(Debug, Clone, PartialEq)]
pub struct ElementSighting {
    pub selection: ElementSightingSelection,
    pub matched_by: Option<ElementMatchKind>,
    /// Candidates whose frame meets the screen, selected or not. `disappears` waits for zero.
    pub on_screen_candidate_count: usize,
    /// The element a tap would reach, for the platform hit-test. Absent when nothing was found.
    pub grounding: Option<Box<GroundedElement>>,
    /// What the tap's own tree rule says is drawn over the element (`ElementQueryResolver`).
    pub tree_covered_by: Option<String>,
    /// Who draws a system surface over the app when the query found nothing at all (the tap's
    /// `system_overlay_present` rule, `ElementQueryResolver::system_overlay_owner`).
    pub system_overlay_owner: Option<String>,
}

impl ElementSighting {
    /// A read with no grounding, cover or overlay; set those on the value.
    pub fn new(
        selection: ElementSightingSelection,
        matched_by: Option<ElementMatchKind>,
        on_screen_candidate_count: usize,
    ) -> Self {
        Self {
            selection,
            matched_by,
            on_screen_candidate_count,
            grounding: None,
            tree_covered_by: None,
            system_overlay_owner: None,
        }
    }

    pub fn candidate_count(&self) -> usize {
        match &self.selection {
            ElementSightingSelection::NotFound => 0,
            ElementSightingSelection::Ambiguous { candidate_count }
            | ElementSightingSelection::Found {
                candidate_count, ..
            } => *candidate_count,
        }
    }

    pub fn element(&self) -> Option<&ElementWaitElement> {
        match &self.selection {
            ElementSightingSelection::Found { element, .. } => Some(element),
            _ => None,
        }
    }
}

/// What the hit-test found at the element's activation point.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum ElementCoverage {
    Clear,
    /// The platform probed the point but could not confirm a touch recipient. Keep observing without
    /// naming a cover or moving the screen.
    Unconfirmed,
    /// `cause` names what is on top (its label or role), for the caller.
    Covered {
        cause: String,
    },
}

/// The answer of an element wait.
#[derive(Debug, Clone, PartialEq)]
pub struct ElementWaitOutcome {
    pub until: ElementWaitUntil,
    pub satisfied: bool,
    pub state: ElementWaitState,
    pub matched_by: Option<ElementMatchKind>,
    /// For `hasText`: whether the text matched exactly or only tolerantly.
    pub text_matched_by: Option<ElementMatchKind>,
    pub candidate_count: usize,
    pub element: Option<ElementWaitElement>,
    /// What covered the element, when `state` is `covered`.
    pub covered_by: Option<String>,
    /// Who draws the system surface over the app, when `state` is `systemOverlay`.
    pub system_owner: Option<String>,
}

/// The verdict before any hit-test. `needs_coverage` means everything else qualified and only the
/// hit-test can still say no.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Verdict {
    pub state: ElementWaitState,
    pub satisfied: bool,
    pub needs_coverage: bool,
    pub text_matched_by: Option<ElementMatchKind>,
}

impl Verdict {
    fn unmet(state: ElementWaitState) -> Self {
        Self {
            state,
            satisfied: false,
            needs_coverage: false,
            text_matched_by: None,
        }
    }
}

pub struct ElementWaitEvaluator;

impl ElementWaitEvaluator {
    /// Two reads whose frames differ by at most this many points count as the same place (about
    /// 0.005 of a normalized screen on a phone).
    pub const STABILITY_TOLERANCE_POINTS: f64 = 2.0;

    pub fn evaluate(
        sighting: &ElementSighting,
        condition: &ElementWaitCondition,
        previous_frame: Option<&ScreenRect>,
    ) -> Verdict {
        use ElementSightingSelection as Selection;
        use ElementWaitState as State;
        use ElementWaitUntil as Until;
        if condition.until == Until::Disappears {
            let gone = sighting.on_screen_candidate_count == 0;
            let state = match sighting.selection {
                Selection::NotFound => State::NotFound,
                _ if gone => State::Offscreen,
                _ => State::Present,
            };
            return Verdict {
                satisfied: gone,
                ..Verdict::unmet(state)
            };
        }
        match &sighting.selection {
            // Nothing matched while a system surface covers the app: not "absent", the app is
            // behind the surface. The wait keeps going (the user may answer it).
            Selection::NotFound => Verdict::unmet(if sighting.system_overlay_owner.is_none() {
                State::NotFound
            } else {
                State::SystemOverlay
            }),
            Selection::Ambiguous { .. } => Verdict::unmet(State::Ambiguous),
            Selection::Found { element, .. } => {
                if !element.on_screen {
                    return Verdict::unmet(State::Offscreen);
                }
                match condition.until {
                    Until::Appears | Until::Disappears => Verdict {
                        satisfied: true,
                        ..Verdict::unmet(State::Present)
                    },
                    Until::HasText => {
                        let found = condition.text.as_deref().and_then(|text| {
                            match_fields(
                                &[
                                    element.value.as_deref(),
                                    element.label.as_deref(),
                                    element.title.as_deref(),
                                ],
                                text,
                            )
                        });
                        Verdict {
                            state: if found.is_none() {
                                State::TextMismatch
                            } else {
                                State::Present
                            },
                            satisfied: found.is_some(),
                            needs_coverage: false,
                            text_matched_by: found,
                        }
                    }
                    Until::Actionable => {
                        // The tap lands on the activation point: a sliver on screen with its center
                        // off it (a row half under the top edge after a scroll) is not actionable
                        // yet. The tap's resolver refuses the same element as `offscreen` (measured
                        // on the Expo sample: "actionable" at y = -43).
                        if element.activation_point.is_none() {
                            return Verdict::unmet(State::Offscreen);
                        }
                        if element.enabled == Some(false) {
                            return Verdict::unmet(State::Disabled);
                        }
                        let stable = element
                            .frame_in_screen_points
                            .as_ref()
                            .zip(previous_frame)
                            .is_some_and(|(frame, previous)| Self::is_stable(frame, previous));
                        if !stable {
                            return Verdict::unmet(State::Moving);
                        }
                        Verdict {
                            satisfied: true,
                            needs_coverage: true,
                            ..Verdict::unmet(State::Actionable)
                        }
                    }
                }
            }
        }
    }

    /// Applies a hit-test answer to a verdict that asked for one. An unknown answer (`None`: the
    /// surface could not hit-test) leaves the verdict standing; the caller logs why.
    pub fn applying(
        coverage: Option<&ElementCoverage>,
        verdict: Verdict,
    ) -> (Verdict, Option<String>) {
        if !verdict.needs_coverage {
            return (verdict, None);
        }
        match coverage {
            Some(ElementCoverage::Unconfirmed) => {
                (Verdict::unmet(ElementWaitState::Present), None)
            }
            Some(ElementCoverage::Covered { cause }) => (
                Verdict::unmet(ElementWaitState::Covered),
                Some(cause.clone()),
            ),
            _ => (verdict, None),
        }
    }

    pub fn is_stable(current: &ScreenRect, previous: &ScreenRect) -> bool {
        let tolerance = Self::STABILITY_TOLERANCE_POINTS;
        (current.x - previous.x).abs() <= tolerance
            && (current.y - previous.y).abs() <= tolerance
            && (current.width - previous.width).abs() <= tolerance
            && (current.height - previous.height).abs() <= tolerance
    }

    /// Whether a frame meets the viewport (any overlap). An element scrolled off the tree but kept
    /// by it does not count as on screen.
    pub fn meets_viewport(frame: &ScreenRect, viewport: &ScreenRect) -> bool {
        frame.width > 0.0
            && frame.height > 0.0
            && frame.x < viewport.x + viewport.width
            && frame.x + frame.width > viewport.x
            && frame.y < viewport.y + viewport.height
            && frame.y + frame.height > viewport.y
    }

    /// The activation point or frame center, normalized to the viewport.
    pub fn normalized_point(
        point: Option<ScreenPoint>,
        or_center_of: &ScreenRect,
        viewport: &ScreenRect,
    ) -> Option<NormalizedPoint> {
        if !(viewport.width > 0.0 && viewport.height > 0.0) {
            return None;
        }
        let point = point.unwrap_or_else(|| or_center_of.center());
        let x = (point.x - viewport.x) / viewport.width;
        let y = (point.y - viewport.y) / viewport.height;
        NormalizedPoint::new(x, y).ok()
    }
}
