//! Whether a screen has finished arriving, for an agent waiting on it. Read from the snapshot's own
//! nodes, with no extra read. A `settled` wait closes only on `ready`; `change` ignores it and the
//! agent reads it in the terminal snapshot.
//!
//! - `ready`: nothing below holds.
//! - `loading`: a spinner, a progress indicator with no value. Never read from text (a word list
//!   covers one language); an animated loader without a spinner node is the visual signal's job.
//! - `blank`: no node carries content, only structure.
//! - `transitioning`: two screens on top of each other, one sliding out past the left edge over
//!   another branch (iOS push, measured: the leaving screen at `x=-105` for 350-430 ms).

pub use trail_api::PerceptionReadiness;

use super::{PerceptionElement, PerceptionRole};
use crate::screen::{ScreenGeometry, ScreenRect};
use crate::text::{has_text, trimmed};

/// One rule for every platform and surface. It never reads names or images of a particular app, and
/// it never holds a screen that can still be scrolled or left: only the three states above wait, and
/// a wait always has its ceiling.
pub struct PerceptionReadinessClassifier;

impl PerceptionReadinessClassifier {
    /// Precedence: `transitioning` > `loading` > `blank` > `ready` (a lone spinner is loading,
    /// though it carries no text).
    pub fn readiness(
        elements: &[PerceptionElement],
        geometry: &ScreenGeometry,
    ) -> PerceptionReadiness {
        let viewport = &geometry.viewport_in_screen_points;
        if is_transitioning(elements, viewport) {
            PerceptionReadiness::Transitioning
        } else if elements.iter().any(|e| is_loading(e, viewport)) {
            PerceptionReadiness::Loading
        } else if !elements.iter().any(carries_content) {
            PerceptionReadiness::Blank
        } else {
            PerceptionReadiness::Ready
        }
    }
}

/// Roles that only lay out other nodes: they count as content only with text of their own.
fn is_structural(role: PerceptionRole) -> bool {
    use PerceptionRole::*;
    matches!(role, Application | Window | Other | ScrollView | List)
}

fn carries_content(element: &PerceptionElement) -> bool {
    let labelled = has_text(element.label.as_deref()) || has_text(element.value.as_deref());
    if is_structural(element.role) {
        return labelled;
    }
    labelled
        || has_text(element.accessibility_identifier.as_deref())
        || has_text(element.placeholder.as_deref())
}

fn is_loading(element: &PerceptionElement, viewport: &ScreenRect) -> bool {
    // A bar with a value ("50%") is progress the screen shows, not a screen loading. An iOS spinner
    // says "1" (animating) or "0": a busy flag, not progress (iOS 26.2). Labels and other values are
    // never read: they are words in the app's language.
    element.role == PerceptionRole::ProgressIndicator
        && is_on_screen(&element.frame_in_screen_points, viewport)
        && !shows_progress(element.value.as_deref())
}

fn shows_progress(value: Option<&str>) -> bool {
    value
        .map(trimmed)
        .is_some_and(|v| !v.is_empty() && v != "0" && v != "1")
}

/// A node whose left edge is past the screen's left edge while part of it shows, laid over a node
/// of another branch (neither holds the other). Both carry content, so a background layer or a
/// carousel peeking at the edge is not a second screen.
fn is_transitioning(elements: &[PerceptionElement], viewport: &ScreenRect) -> bool {
    let counts = |e: &PerceptionElement| carries_content(e) && !is_structural(e.role);
    let leaving: Vec<usize> = (0..elements.len())
        .filter(|&i| {
            let frame = elements[i].frame_in_screen_points;
            frame.width > 0.0
                && frame.height > 0.0
                && frame.x < viewport.x - 1.0
                && frame.x + frame.width > viewport.x + 1.0
                && counts(&elements[i])
        })
        .collect();
    if leaving.is_empty() {
        return false;
    }
    let parents = parent_indices(elements);
    leaving.iter().any(|&index| {
        let frame = elements[index].frame_in_screen_points;
        elements.iter().enumerate().any(|(other, candidate)| {
            other != index
                && candidate.frame_in_screen_points.x >= viewport.x - 1.0
                && counts(candidate)
                && overlaps(&frame, &candidate.frame_in_screen_points)
                && !is_ancestor(index, other, &parents)
                && !is_ancestor(other, index, &parents)
        })
    })
}

fn overlaps(a: &ScreenRect, b: &ScreenRect) -> bool {
    let width = (a.x + a.width).min(b.x + b.width) - a.x.max(b.x);
    let height = (a.y + a.height).min(b.y + b.height) - a.y.max(b.y);
    width > 1.0 && height > 1.0
}

fn is_on_screen(frame: &ScreenRect, viewport: &ScreenRect) -> bool {
    if !(frame.width > 0.0 && frame.height > 0.0) {
        return false;
    }
    let center = frame.center();
    center.x >= viewport.x
        && center.x <= viewport.x + viewport.width
        && center.y >= viewport.y
        && center.y <= viewport.y + viewport.height
}

/// Preorder with depths: each node's parent is the nearest earlier node one level up.
fn parent_indices(elements: &[PerceptionElement]) -> Vec<Option<usize>> {
    let mut stack: Vec<usize> = Vec::new();
    let mut parents = Vec::with_capacity(elements.len());
    for (index, element) in elements.iter().enumerate() {
        while stack
            .last()
            .is_some_and(|&last| elements[last].depth >= element.depth)
        {
            stack.pop();
        }
        parents.push(stack.last().copied());
        stack.push(index);
    }
    parents
}

fn is_ancestor(ancestor: usize, index: usize, parents: &[Option<usize>]) -> bool {
    let mut current = parents[index];
    while let Some(parent) = current {
        if parent == ancestor {
            return true;
        }
        current = parents[parent];
    }
    false
}
