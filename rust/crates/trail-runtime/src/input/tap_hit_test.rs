//! The one rule for what a hit-test at a target's touch point means, shared by every platform that
//! hit-tests before a tap, by the element wait and by the scroll until an element (CLI and MCP get
//! the same answer). The refusal reasons are stable codes in the `target_not_actionable` error:
//! `target_covered` (something else holds the point), `target_not_hittable` (the tree says the
//! element cannot take a touch) and `target_moved` (the geometry changed between resolving the
//! target and touching it).

use trail_base::{TrailError, TrailErrorCode, TrailErrorDetail};

use super::{ElementSignature, GroundedElement, UndispatchedInput};
use crate::perception::PerceptionRole;
use crate::screen::{ScreenPoint, ScreenRect};
use crate::synchronization::ElementCoverage;

pub mod tap_refusal_reason {
    pub const COVERED: &str = "target_covered";
    pub const NOT_HITTABLE: &str = "target_not_hittable";
    pub const MOVED: &str = "target_moved";
}

/// Slack, in points, when a platform reports a frame a hair different from the snapshot's
/// (rounding).
pub const FRAME_TOLERANCE: f64 = 2.0;

#[derive(Debug, Clone, PartialEq)]
pub enum TapHitVerdict {
    /// The occupant is the target, or its content.
    Clear,
    /// The platform answered an element that does not even hold the touch point (a stale or
    /// ancestor answer, a toolbar item's neighbour): it proves nothing about the target, so the
    /// touch goes on.
    UnrelatedOccupant { frame: ScreenRect },
    /// The occupant is the same element as the target but drawn somewhere else: the screen moved
    /// after the target was resolved.
    Moved { current: ScreenRect },
    /// Something else holds the point; `cause` names it.
    Covered { cause: String },
}

pub struct TapHitTest;

impl TapHitTest {
    /// How a screen over the element is named to the caller: it has no label of its own.
    pub const SCREEN_COVER: &str = "another screen";

    /// Whether `recipient`, what the app's own touch routing finds at `point`, is a screen drawn
    /// over the target: a box that holds the point and has the size of the viewport, while the target
    /// does not, and that is not a container the target is in. The size is what tells it from
    /// everything that takes a touch for the target or lets it through: those answer the target, its
    /// content or a box of their own. A panel still sliding keeps the size of the screen, wherever it
    /// is; the content of a list is longer than the screen.
    ///
    /// A full-screen view with a role (a map, a photo) says nothing: the routing can answer it for a
    /// control drawn over it, and when it is the one on top the hit-test of accessibility finds it too.
    pub fn is_under_screen(
        grounding: &GroundedElement,
        recipient: &ElementSignature,
        point: ScreenPoint,
        viewport: &ScreenRect,
    ) -> bool {
        let frame = &recipient.frame_in_screen_points;
        recipient.role == PerceptionRole::Other
            && Self::holds(frame, point)
            && Self::is_screen_sized(frame, viewport)
            && !Self::is_screen_sized(&grounding.signature.frame_in_screen_points, viewport)
            && !grounding.has_named_ancestor(recipient)
    }

    fn is_screen_sized(frame: &ScreenRect, viewport: &ScreenRect) -> bool {
        (frame.width - viewport.width).abs() <= FRAME_TOLERANCE
            && (frame.height - viewport.height).abs() <= FRAME_TOLERANCE
    }

    fn holds(frame: &ScreenRect, point: ScreenPoint) -> bool {
        point.x >= frame.x - 1.0
            && point.x <= frame.x + frame.width + 1.0
            && point.y >= frame.y - 1.0
            && point.y <= frame.y + frame.height + 1.0
    }

    /// Where the platform would touch the element: its activation point, else the centre of its
    /// frame.
    pub fn touch_point(grounding: &GroundedElement) -> Option<ScreenPoint> {
        grounding.activation_point_in_screen_points.or_else(|| {
            let frame = &grounding.signature.frame_in_screen_points;
            (!frame.is_empty()).then(|| frame.center())
        })
    }

    /// Judges what the hit-test found at `point`. `name` is how the platform names the occupant for
    /// the caller.
    pub fn judge(
        grounding: &GroundedElement,
        occupant: &ElementSignature,
        name: &str,
        point: ScreenPoint,
        accessibility_process_id: Option<i64>,
    ) -> TapHitVerdict {
        let frame = occupant.frame_in_screen_points;
        if !frame.is_empty() && !Self::holds(&frame, point) {
            return TapHitVerdict::UnrelatedOccupant { frame };
        }
        if !grounding.is_hit(occupant, accessibility_process_id) {
            return TapHitVerdict::Covered { cause: name.to_owned() };
        }
        // Only the element itself says where it is: a child (the text inside a button) lies inside
        // it.
        let target = grounding.signature.frame_in_screen_points;
        let slack = FRAME_TOLERANCE;
        let contained = frame.x >= target.x - slack
            && frame.y >= target.y - slack
            && frame.x + frame.width <= target.x + target.width + slack
            && frame.y + frame.height <= target.y + target.height + slack;
        if GroundedElement::same_identity(&grounding.signature, occupant)
            && !frame.is_empty()
            && !contained
            && Self::moved(&target, &frame)
        {
            return TapHitVerdict::Moved { current: frame };
        }
        TapHitVerdict::Clear
    }

    /// The wait/scroll reading of a verdict: only a real cover counts; a moved target is a fresh
    /// read away.
    pub fn coverage(verdict: &TapHitVerdict) -> ElementCoverage {
        match verdict {
            TapHitVerdict::Covered { cause } => ElementCoverage::Covered { cause: cause.clone() },
            _ => ElementCoverage::Clear,
        }
    }

    pub fn moved(old: &ScreenRect, new: &ScreenRect) -> bool {
        (old.x - new.x).abs() > FRAME_TOLERANCE
            || (old.y - new.y).abs() > FRAME_TOLERANCE
            || (old.width - new.width).abs() > FRAME_TOLERANCE
            || (old.height - new.height).abs() > FRAME_TOLERANCE
    }

    pub fn covered_error(
        cause: &str,
        element_id: &str,
        action_id: Option<&str>,
        extra: Vec<TrailErrorDetail>,
    ) -> TrailError {
        let error = refusal(
            format!(
                "\"{cause}\" covers the element at the point that would activate it, so the tap \
                 would land on it instead. Scroll the element into the clear and ask again."
            ),
            action_id,
            element_id,
        )
        .detail("reason", tap_refusal_reason::COVERED)
        .detail("cause", cause);
        with_details(error, extra)
    }

    /// Another screen is over the whole app ([`Self::is_under_screen`]). Nothing was tapped and it
    /// leaves by itself, so the same request can be made again.
    pub fn under_screen_error(element_id: &str, action_id: Option<&str>) -> TrailError {
        let error = refusal(
            "Another screen covers the element, so the tap would land on that screen and nothing was tapped. \
             Wait for the element to be actionable and ask again.",
            action_id,
            element_id,
        )
        .retryable(true)
        .detail("reason", tap_refusal_reason::COVERED)
        .detail("cause", Self::SCREEN_COVER);
        UndispatchedInput::mark(error)
    }

    /// Whether [`Self::under_screen_error`] is what stopped the action. The screen over the app is
    /// not in the accessibility tree: once it left, the element reads the same as before.
    pub fn stopped_under_screen(error: &TrailError) -> bool {
        error.detail_value("cause") == Some(Self::SCREEN_COVER) && UndispatchedInput::marks(error)
    }

    /// `cause` is why the tree says no touch can land: `disabled`, `offscreen`,
    /// `no_activation_point`.
    pub fn not_hittable_error(
        cause: &str,
        message: impl Into<String>,
        element_id: &str,
        action_id: Option<&str>,
        extra: Vec<TrailErrorDetail>,
    ) -> TrailError {
        let error = refusal(message, action_id, element_id)
            .detail("reason", tap_refusal_reason::NOT_HITTABLE)
            .detail("cause", cause);
        with_details(error, extra)
    }

    pub fn moved_error(old: &ScreenRect, new: &ScreenRect, element_id: &str, action_id: Option<&str>) -> TrailError {
        let describe = |r: &ScreenRect| format!("{:.1},{:.1},{:.1},{:.1}", r.x, r.y, r.width, r.height);
        refusal(
            "The element moved on screen after it was resolved, so the touch point is stale and \
             nothing was tapped. Ask again to read it where it is now.",
            action_id,
            element_id,
        )
        .retryable(true)
        .detail("reason", tap_refusal_reason::MOVED)
        .detail("frame", describe(old))
        .detail("currentFrame", describe(new))
    }
}

fn refusal(message: impl Into<String>, action_id: Option<&str>, element_id: &str) -> TrailError {
    let mut error = TrailError::new(TrailErrorCode::TargetNotActionable, message);
    if let Some(action_id) = action_id {
        error = error.detail("actionId", action_id);
    }
    error.detail("elementId", element_id)
}

fn with_details(mut error: TrailError, extra: Vec<TrailErrorDetail>) -> TrailError {
    error.details.extend(extra);
    error
}
