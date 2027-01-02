//! The one scroll algorithm. Pure over its reads and swipes, so CLI, MCP, Desktop and
//! `scroll_into_view` run exactly this, and tests run it without a device.
//!
//! It swipes inside the container, not the screen centre; it stops at the end of the list instead
//! of spending every swipe; the direction comes from where the target is; and "reached" means the
//! element wait's own verdict: on screen, enabled, steady, not covered — never "inside the
//! viewport" (a target behind a tab bar is not reached). A target seen but covered or cut by an
//! edge is brought into the clear band by one slow swipe sized from its own geometry
//! (`correction`), never by another page that carries it past.

use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{RuntimeClock, TrailError, TrailErrorCode, TrailErrorDetail, TrailResult};
use trail_logging::{Area, LogValue, Logger};

use super::{ElementCoverage, ElementSighting, ElementWaitEvaluator, ElementWaitOutcome, ElementWaitState};
use crate::input::{
    CoverageRule, CoverageStructure, ElementQueryResolver, GroundedElement, InputDuration, NormalizedPoint, Selection,
    TapHitTest, tap_refusal_reason,
};
use crate::perception::{PerceptionElement, PerceptionRole, PerceptionSnapshot};
use crate::screen::ScreenRect;
use crate::session::{
    ScrollDirection, ScrollDirectionExt, ScrollOutcome, ScrollRequest, ScrollResult, SessionComponentFailure,
};

static LOG: Logger = Logger::new(Area::Runtime, "scroll");

/// One swipe of a scroll, in normalized screen coordinates.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ScrollGesture {
    pub from: NormalizedPoint,
    pub to: NormalizedPoint,
    pub duration: InputDuration,
}

/// What a scroll reads and does on the device.
#[async_trait]
pub trait ScrollSurface: Send + Sync {
    /// Reads the application's Perception now.
    async fn read(&self) -> TrailResult<Arc<PerceptionSnapshot>>;

    /// Performs one swipe and returns the settled snapshot after it, when the completion read one.
    /// `before` is the reading the swipe was decided on, which the completion compares with.
    async fn swipe(
        &self,
        gesture: ScrollGesture,
        before: &Arc<PerceptionSnapshot>,
    ) -> TrailResult<Option<Arc<PerceptionSnapshot>>>;

    /// What answers a hit-test at the element's activation point; `None` when the surface cannot
    /// tell.
    async fn probe_coverage(&self, grounding: GroundedElement) -> TrailResult<Option<ElementCoverage>>;

    /// Whether the last swipe left the pixels different from how they were, read when the
    /// accessibility tree says it moved nothing. A list that bounced at its end and came back did
    /// not move.
    async fn swipe_moved_pixels(&self) -> bool {
        false
    }
}

/// The scroll algorithm and its pure rules.
pub struct ScrollEngine;

/// The axis a scroll moves along.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ScrollAxis {
    Vertical,
    Horizontal,
}

/// The part of the container where a touch reaches its content: its visible part, less the bars
/// of fixed chrome, tab bars and keyboard drawn over it (the coverage rule, the same covers the
/// tap refuses on). A cover above the band's middle lowers its top; one below raises its bottom.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ScrollClearBand {
    pub min_x: f64,
    pub min_y: f64,
    pub max_x: f64,
    pub max_y: f64,
}

impl ScrollClearBand {
    pub fn centre_x(&self) -> f64 {
        (self.min_x + self.max_x) / 2.0
    }

    pub fn centre_y(&self) -> f64 {
        (self.min_y + self.max_y) / 2.0
    }

    pub fn holds(&self, frame: &ScreenRect, axis: ScrollAxis) -> bool {
        match axis {
            ScrollAxis::Vertical => frame.y >= self.min_y - 1.0 && frame.y + frame.height <= self.max_y + 1.0,
            ScrollAxis::Horizontal => frame.x >= self.min_x - 1.0 && frame.x + frame.width <= self.max_x + 1.0,
        }
    }

    pub fn fits(&self, frame: &ScreenRect, axis: ScrollAxis) -> bool {
        match axis {
            ScrollAxis::Vertical => frame.height <= self.max_y - self.min_y,
            ScrollAxis::Horizontal => frame.width <= self.max_x - self.min_x,
        }
    }
}

impl ScrollEngine {
    /// How much of the container one swipe moves: 0.78→0.22 of a screen is ~56%. 60% of the
    /// container keeps an overlap so nothing is skipped.
    pub const PAGE_FRACTION: f64 = 0.6;
    /// Corrective swipes (the target seen, but covered or cut by an edge) before giving up.
    pub const MAXIMUM_CORRECTIONS: u32 = 3;
    /// A corrective swipe travels at most this share of the clear band, so it starts and ends
    /// inside it (never on a bar).
    pub const CORRECTION_BAND_FRACTION: f64 = 0.8;
    /// Slower than a page swipe: the content follows the finger and stops with it, with little
    /// momentum, so the target lands where it was aimed (a page swipe carried the target from
    /// under the tab bar to under the navigation bar).
    pub const CORRECTION_MILLISECONDS: u64 = 700;
    /// A target closer than this to the centre of the clear band needs no correction.
    pub const CORRECTION_SLACK_POINTS: f64 = 4.0;
    /// The smallest swipe a turn back after an overshoot uses.
    pub const MINIMUM_FRACTION: f64 = 0.1;
    /// Turns back after an overshoot before giving up.
    pub const MAXIMUM_OVERSHOOT_REVERSALS: u32 = 4;
    /// Slow enough to carry little momentum, which is what keeps `PAGE_FRACTION`'s overlap. Measured on
    /// a physical Android phone: at 350 ms the list went 46% past the finger, more than a whole page, and
    /// rows between two pages were never seen; at 700 ms, 8%. The list also stops sooner, so the slower
    /// swipe costs about 0.2 s a page.
    pub const SWIPE_MILLISECONDS: u64 = 700;
    /// How long a swipe that shows no change is watched for one. The finger drags the content before the
    /// swipe is acknowledged, so a list that has not moved by then is at its end; the algorithm still
    /// proves the end with another swipe.
    pub const UNCHANGED_PATIENCE_NANOSECONDS: u64 = 800_000_000;
    /// Reads that may disagree with the one before them until the first swipe goes out anyway: a
    /// screen that never rests (a ticking counter) still scrolls.
    pub const MAXIMUM_ARRIVAL_READS: u32 = 5;
    /// Share of a scroller's visible height left out at its top and at its bottom by the second
    /// try of a swipe that moved nothing.
    pub const CENTRAL_BAND_TOP_INSET: f64 = 0.25;
    pub const CENTRAL_BAND_BOTTOM_INSET: f64 = 0.12;
    /// A read that a concurrent mutation made stale is retried after this pause.
    pub const STALE_READ_PAUSE_NANOSECONDS: u64 = 50_000_000;

    /// Scrolls until the request's element qualifies, or one page when it names none.
    pub async fn run(
        request: &ScrollRequest,
        application_id: &str,
        deadline: u64,
        clock: &dyn RuntimeClock,
        surface: &dyn ScrollSurface,
    ) -> TrailResult<ScrollResult> {
        let state = ScrollRunState::new(request.clone());
        let snapshot = read_fresh(surface, clock, deadline, &state).await?;
        Run { request, deadline, clock, surface, state, snapshot, previous_frame: None, arrival_reads: 0 }
            .run(application_id)
            .await
    }

    // MARK: - Pure rules

    /// The platform's own word wins: Android says `scrollable=false` on a ScrollView of a screen
    /// stacked behind the one in front (measured on a production app: three full-screen
    /// ScrollViews behind the real one). The role only counts when the platform says nothing
    /// (iOS).
    pub fn is_scrollable(element: &PerceptionElement) -> bool {
        if let Some(scrollable) = element.scrollable {
            return scrollable;
        }
        element.role == PerceptionRole::ScrollView || element.role == PerceptionRole::List
    }

    /// The nearest ancestor that scrolls and shows on screen. One scrolled wholly off it (a
    /// carousel above the fold) has nowhere to put a finger: what holds it has to scroll first.
    pub fn scrollable_ancestor<'s>(
        element: &PerceptionElement,
        snapshot: &'s PerceptionSnapshot,
    ) -> Option<&'s PerceptionElement> {
        let viewport = &snapshot.geometry.viewport_in_screen_points;
        let by_id = elements_by_id(snapshot);
        let mut parent_id = element.parent_element_id.as_deref();
        while let Some(id) = parent_id
            && let Some(parent) = by_id.get(id)
        {
            if Self::is_scrollable(parent) && visible_area(&parent.frame_in_screen_points, viewport) > 0.0 {
                return Some(parent);
            }
            parent_id = parent.parent_element_id.as_deref();
        }
        None
    }

    /// Roles that are never the scrolled content itself.
    const NOT_CONTAINERS: [PerceptionRole; 3] =
        [PerceptionRole::Keyboard, PerceptionRole::TabBar, PerceptionRole::NavigationBar];
    /// The application and its windows: the screen, a container only as the last resort.
    const ROOTS: [PerceptionRole; 2] = [PerceptionRole::Application, PerceptionRole::Window];

    /// A container with at least two direct children, one of which runs past an edge of the
    /// screen: content larger than what shows. Only a fallback when nothing says it scrolls.
    pub fn is_overflowing(element: &PerceptionElement, snapshot: &PerceptionSnapshot, allowing_root: bool) -> bool {
        if Self::NOT_CONTAINERS.contains(&element.role) || (!allowing_root && Self::ROOTS.contains(&element.role)) {
            return false;
        }
        let viewport = &snapshot.geometry.viewport_in_screen_points;
        let children: Vec<&PerceptionElement> = snapshot
            .elements
            .iter()
            .filter(|child| child.parent_element_id.as_deref() == Some(element.element_id.as_str()))
            .collect();
        if children.len() < 2 {
            return false;
        }
        let tolerance = 1.0;
        children.iter().any(|child| {
            let frame = &child.frame_in_screen_points;
            if !(frame.width > 0.0 && frame.height > 0.0) {
                return false;
            }
            frame.y + frame.height > viewport.y + viewport.height + tolerance
                || frame.y < viewport.y - tolerance
                || frame.x + frame.width > viewport.x + viewport.width + tolerance
                || frame.x < viewport.x - tolerance
        })
    }

    /// The nearest ancestor whose content overflows the screen and that shows on it. A form
    /// section scrolled wholly past an edge holds fields beyond that edge too, yet it is not what
    /// scrolls.
    pub fn overflowing_ancestor<'s>(
        element: &PerceptionElement,
        snapshot: &'s PerceptionSnapshot,
    ) -> Option<&'s PerceptionElement> {
        let viewport = &snapshot.geometry.viewport_in_screen_points;
        let by_id = elements_by_id(snapshot);
        let mut parent_id = element.parent_element_id.as_deref();
        while let Some(id) = parent_id
            && let Some(parent) = by_id.get(id)
        {
            if Self::is_overflowing(parent, snapshot, false)
                && visible_area(&parent.frame_in_screen_points, viewport) > 0.0
            {
                return Some(parent);
            }
            parent_id = parent.parent_element_id.as_deref();
        }
        None
    }

    pub fn largest_overflowing(snapshot: &PerceptionSnapshot) -> Option<&PerceptionElement> {
        let viewport = &snapshot.geometry.viewport_in_screen_points;
        first_greatest(
            snapshot
                .elements
                .iter()
                .filter(|element| Self::is_overflowing(element, snapshot, false))
                .map(|element| (element, visible_area(&element.frame_in_screen_points, viewport)))
                .filter(|(_, area)| *area > 0.0),
            |(_, area)| *area,
        )
        .map(|(element, _)| element)
    }

    /// The deepest application or window whose own children overflow the screen.
    pub fn overflowing_root(snapshot: &PerceptionSnapshot) -> Option<&PerceptionElement> {
        first_greatest(
            snapshot
                .elements
                .iter()
                .filter(|element| Self::ROOTS.contains(&element.role) && Self::is_overflowing(element, snapshot, true)),
            |element| element.depth,
        )
    }

    pub fn largest_scrollable(snapshot: &PerceptionSnapshot) -> Option<&PerceptionElement> {
        let viewport = &snapshot.geometry.viewport_in_screen_points;
        // Ties keep document order: the outer container comes first.
        first_greatest(
            snapshot
                .elements
                .iter()
                .filter(|element| Self::is_scrollable(element))
                .map(|element| (element, visible_area(&element.frame_in_screen_points, viewport)))
                .filter(|(_, area)| *area > 0.0),
            |(_, area)| *area,
        )
        .map(|(element, _)| element)
    }

    /// Where an offscreen target sits relative to the viewport; `None` when unknown or on screen.
    pub fn auto_direction(
        target: Option<&PerceptionElement>,
        snapshot: &PerceptionSnapshot,
    ) -> Option<ScrollDirection> {
        let frame = &target?.frame_in_screen_points;
        if !(frame.width > 0.0 || frame.height > 0.0) {
            return None;
        }
        let viewport = &snapshot.geometry.viewport_in_screen_points;
        let centre_x = frame.x + frame.width / 2.0;
        let centre_y = frame.y + frame.height / 2.0;
        if centre_y > viewport.y + viewport.height {
            return Some(ScrollDirection::Down);
        }
        if centre_y < viewport.y {
            return Some(ScrollDirection::Up);
        }
        if centre_x > viewport.x + viewport.width {
            return Some(ScrollDirection::Right);
        }
        if centre_x < viewport.x {
            return Some(ScrollDirection::Left);
        }
        // Inside the viewport's span yet not reached (covered by a bar at an edge): move it toward
        // the middle, away from the nearer edge.
        Some(if centre_y > viewport.y + viewport.height / 2.0 { ScrollDirection::Down } else { ScrollDirection::Up })
    }

    /// The edge an element lies wholly beyond, by its centre; `None` when its centre is on screen.
    pub fn offscreen_side(element: &PerceptionElement, snapshot: &PerceptionSnapshot) -> Option<ScrollDirection> {
        let frame = &element.frame_in_screen_points;
        if !(frame.width > 0.0 || frame.height > 0.0) {
            return None;
        }
        let viewport = &snapshot.geometry.viewport_in_screen_points;
        let centre_x = frame.x + frame.width / 2.0;
        let centre_y = frame.y + frame.height / 2.0;
        if centre_y > viewport.y + viewport.height {
            return Some(ScrollDirection::Down);
        }
        if centre_y < viewport.y {
            return Some(ScrollDirection::Up);
        }
        if centre_x > viewport.x + viewport.width {
            return Some(ScrollDirection::Right);
        }
        if centre_x < viewport.x {
            return Some(ScrollDirection::Left);
        }
        None
    }

    // MARK: - Correction

    pub fn axis(state: &ScrollRunState) -> ScrollAxis {
        match state.direction.unwrap_or(state.request.direction) {
            ScrollDirection::Left | ScrollDirection::Right => ScrollAxis::Horizontal,
            ScrollDirection::Up | ScrollDirection::Down | ScrollDirection::Auto => ScrollAxis::Vertical,
        }
    }

    pub fn clear_band(
        snapshot: &PerceptionSnapshot,
        container: &PerceptionElement,
        target: &PerceptionElement,
    ) -> Option<ScrollClearBand> {
        let viewport = &snapshot.geometry.viewport_in_screen_points;
        let frame = &container.frame_in_screen_points;
        let mut band = ScrollClearBand {
            min_x: frame.x.max(viewport.x),
            min_y: frame.y.max(viewport.y),
            max_x: (frame.x + frame.width).min(viewport.x + viewport.width),
            max_y: (frame.y + frame.height).min(viewport.y + viewport.height),
        };
        if !(band.max_x > band.min_x && band.max_y > band.min_y) {
            return None;
        }
        let items = ElementQueryResolver::coverage_items(snapshot);
        let structure = CoverageStructure::new(&items);
        let target_index = snapshot.elements.iter().position(|element| element == target);
        let target_surface = target_index.and_then(|index| items[index].surface);
        for (position, item) in items.iter().enumerate() {
            if !(item.bar || item.surface.is_some()) {
                continue;
            }
            let Some(cover) = item.cover_frame else { continue };
            if cover.is_empty() || Some(position) == target_index {
                continue;
            }
            // A cover that holds the target (its own bar) or is its own surface (a sibling tab) is
            // not over it.
            if let Some(target_index) = target_index
                && structure.is_ancestor(position, target_index)
            {
                continue;
            }
            if target_surface.is_some() && item.surface == target_surface {
                continue;
            }
            let overlaps_across = cover.x < band.max_x && cover.x + cover.width > band.min_x;
            let overlaps_along = cover.y < band.max_y && cover.y + cover.height > band.min_y;
            if !(overlaps_across && overlaps_along) {
                continue;
            }
            if cover.y + cover.height / 2.0 < band.centre_y() {
                band.min_y = band.min_y.max(cover.y + cover.height);
            } else {
                band.max_y = band.max_y.min(cover.y);
            }
        }
        (band.max_y > band.min_y).then_some(band)
    }

    /// The slow swipe that moves `frame`'s centre to the band's centre along `axis`, travelling at
    /// most `CORRECTION_BAND_FRACTION` of the band and starting and ending inside it. `None` when
    /// the element already sits at the centre (nothing a swipe can fix).
    pub fn correction(
        frame: &ScreenRect,
        band: &ScrollClearBand,
        axis: ScrollAxis,
        viewport: &ScreenRect,
    ) -> Option<ScrollGesture> {
        if !(viewport.width > 0.0 && viewport.height > 0.0) {
            return None;
        }
        let (centre, target, span) = match axis {
            ScrollAxis::Vertical => (band.centre_y(), frame.y + frame.height / 2.0, band.max_y - band.min_y),
            ScrollAxis::Horizontal => (band.centre_x(), frame.x + frame.width / 2.0, band.max_x - band.min_x),
        };
        // The content follows the finger: moving the element by `travel` moves the finger by it.
        let mut travel = centre - target;
        if travel.abs() <= Self::CORRECTION_SLACK_POINTS {
            return None;
        }
        let limit = span * Self::CORRECTION_BAND_FRACTION;
        travel = clamp(travel, -limit, limit);
        let from = centre - travel / 2.0;
        let to = centre + travel / 2.0;
        let (start, end) = match axis {
            ScrollAxis::Vertical => ((band.centre_x(), from), (band.centre_x(), to)),
            ScrollAxis::Horizontal => ((from, band.centre_y()), (to, band.centre_y())),
        };
        let start = normalized(start, viewport)?;
        let end = normalized(end, viewport)?;
        let duration = InputDuration::new(Self::CORRECTION_MILLISECONDS).ok()?;
        Some(ScrollGesture { from: start, to: end, duration })
    }

    /// Android's own word, when it gave one; otherwise the container may move.
    pub fn can_move(container: &PerceptionElement, direction: ScrollDirection) -> bool {
        let flag = if direction.is_forward() { container.can_scroll_forward } else { container.can_scroll_backward };
        flag != Some(false)
    }

    /// The scroller that goes on when `container` cannot move in `direction`: the largest one inside
    /// it, or around it, that the platform says can. A screen whose title collapses is a scroller
    /// around the list, at its end as soon as the title is gone while the list still has rows. One
    /// much smaller than `container` (a carousel in a row) is not what scrolls the screen.
    pub fn nested_scroller<'s>(
        container: &PerceptionElement,
        snapshot: &'s PerceptionSnapshot,
        direction: ScrollDirection,
    ) -> Option<&'s PerceptionElement> {
        let viewport = &snapshot.geometry.viewport_in_screen_points;
        let by_id = elements_by_id(snapshot);
        let is_inside = |element: &PerceptionElement, outer: &str| {
            let mut parent_id = element.parent_element_id.as_deref();
            while let Some(id) = parent_id {
                if id == outer {
                    return true;
                }
                parent_id = by_id.get(id).and_then(|parent| parent.parent_element_id.as_deref());
            }
            false
        };
        let least = visible_area(&container.frame_in_screen_points, viewport) / 2.0;
        first_greatest(
            snapshot
                .elements
                .iter()
                .filter(|element| {
                    let flag =
                        if direction.is_forward() { element.can_scroll_forward } else { element.can_scroll_backward };
                    flag == Some(true)
                        && Self::is_scrollable(element)
                        && (is_inside(element, &container.element_id) || is_inside(container, &element.element_id))
                })
                .map(|element| (element, visible_area(&element.frame_in_screen_points, viewport)))
                .filter(|(_, area)| *area > 0.0 && *area >= least),
            |(_, area)| *area,
        )
        .map(|(element, _)| element)
    }

    /// The container's frame less what the keyboard covers of its bottom: a finger that starts on a
    /// key scrolls nothing. A container inside the keyboard (its emoji) keeps its own.
    pub fn frame_above_keyboard(container: &PerceptionElement, snapshot: &PerceptionSnapshot) -> ScreenRect {
        let frame = container.frame_in_screen_points;
        let items = ElementQueryResolver::coverage_items(snapshot);
        let Some(keyboard) = CoverageRule::keyboard_area(&items) else { return frame };
        let centre_x = frame.x + frame.width / 2.0;
        let over_the_path = (keyboard.x..keyboard.x + keyboard.width).contains(&centre_x)
            && (frame.y..frame.y + frame.height).contains(&keyboard.y);
        if !over_the_path {
            return frame;
        }
        ScreenRect::new(frame.x, frame.y, frame.width, keyboard.y - frame.y)
            .ok()
            .filter(|above| visible_area(above, &snapshot.geometry.viewport_in_screen_points) > 0.0)
            .unwrap_or(frame)
    }

    /// The swipe inside the container's visible part. `down` reveals what is below, so the finger
    /// travels up; `right` reveals what is to the right, so the finger travels left.
    pub fn gesture(
        frame: &ScreenRect,
        viewport: &ScreenRect,
        direction: ScrollDirection,
        fraction: f64,
        central_band: bool,
    ) -> Option<ScrollGesture> {
        let min_x = frame.x.max(viewport.x);
        let max_x = (frame.x + frame.width).min(viewport.x + viewport.width);
        let mut min_y = frame.y.max(viewport.y);
        let mut max_y = (frame.y + frame.height).min(viewport.y + viewport.height);
        if central_band {
            // A scroller whose frame spans the whole screen (a virtualized list) has fixed bars
            // over its top and bottom edges; a finger that starts on one scrolls nothing. The
            // central band keeps both ends of the swipe clear of them.
            let height = max_y - min_y;
            min_y += height * Self::CENTRAL_BAND_TOP_INSET;
            max_y -= height * Self::CENTRAL_BAND_BOTTOM_INSET;
        }
        if !(max_x > min_x && max_y > min_y && viewport.width > 0.0 && viewport.height > 0.0) {
            return None;
        }
        let centre_x = (min_x + max_x) / 2.0;
        let centre_y = (min_y + max_y) / 2.0;
        let half_x = (max_x - min_x) * fraction / 2.0;
        let half_y = (max_y - min_y) * fraction / 2.0;
        let (from, to) = match direction {
            ScrollDirection::Down | ScrollDirection::Auto => {
                ((centre_x, centre_y + half_y), (centre_x, centre_y - half_y))
            }
            ScrollDirection::Up => ((centre_x, centre_y - half_y), (centre_x, centre_y + half_y)),
            ScrollDirection::Right => ((centre_x + half_x, centre_y), (centre_x - half_x, centre_y)),
            ScrollDirection::Left => ((centre_x - half_x, centre_y), (centre_x + half_x, centre_y)),
        };
        let start = normalized(from, viewport)?;
        let end = normalized(to, viewport)?;
        let duration = InputDuration::new(Self::SWIPE_MILLISECONDS).ok()?;
        Some(ScrollGesture { from: start, to: end, duration })
    }

    /// Whether two reads show the same screen.
    fn same_screen(one: &PerceptionSnapshot, other: &PerceptionSnapshot) -> bool {
        one.elements.len() == other.elements.len() && one.elements.iter().map(line).eq(other.elements.iter().map(line))
    }

    /// What the container shows: each descendant's role, texts and frame. A swipe that leaves it
    /// unchanged moved nothing. A container the tree gives no children (some iOS AX lists) is read
    /// through what lies inside its frame instead.
    pub fn signature(container: &PerceptionElement, snapshot: &PerceptionSnapshot) -> Vec<String> {
        Self::signature_where(container, snapshot, |_| true)
    }

    /// When pixels already agree, check that the same rows are on screen. Unlabelled
    /// layout wrappers can resize as a bar outside the list expands or collapses.
    pub fn content_signature(container: &PerceptionElement, snapshot: &PerceptionSnapshot) -> Vec<String> {
        Self::signature_where(container, snapshot, |element| {
            element.role != PerceptionRole::Other
                || element.accessibility_identifier.is_some()
                || element.label.is_some()
                || element.value.is_some()
        })
    }

    fn signature_where(
        container: &PerceptionElement,
        snapshot: &PerceptionSnapshot,
        include: impl Fn(&PerceptionElement) -> bool,
    ) -> Vec<String> {
        let mut inside: HashSet<&str> = HashSet::from([container.element_id.as_str()]);
        let mut lines = Vec::new();
        for element in &snapshot.elements {
            if element.element_id == container.element_id {
                continue;
            }
            let Some(parent) = element.parent_element_id.as_deref() else { continue };
            if !inside.contains(parent) {
                continue;
            }
            inside.insert(element.element_id.as_str());
            if include(element) {
                lines.push(line(element));
            }
        }
        if lines.is_empty() {
            let frame = &container.frame_in_screen_points;
            lines = snapshot
                .elements
                .iter()
                .filter(|element| {
                    element.element_id != container.element_id
                        && contains_centre(frame, &element.frame_in_screen_points)
                        && include(element)
                })
                .map(line)
                .collect();
        }
        lines
    }
}

/// Where a run stands between its reads and swipes.
#[derive(Debug, Clone)]
pub struct ScrollRunState {
    request: ScrollRequest,
    swipes: u32,
    direction: Option<ScrollDirection>,
    /// The direction came from where the target was seen, so reversing it would be wrong.
    direction_from_target: bool,
    reversed_once: bool,
    /// A swipe was tried in a direction the container said it cannot move.
    tried_blocked_direction: bool,
    /// The swipe that moved nothing was tried again through the scroller's central band.
    tried_central_band: bool,
    /// Corrective swipes taken (`correct`).
    corrections: u32,
    /// A covered target with no clear band to aim at took its one ordinary swipe.
    cover_fallback_used: bool,
    reached_end: bool,
    next_fraction: f64,
    /// The fraction of the last swipe, halved when it carried the target past the screen.
    last_fraction: f64,
    /// The edge the target was last seen beyond.
    last_side: Option<ScrollDirection>,
    overshoot_reversals: u32,
    container_id: Option<String>,
    container_stable_id: Option<String>,
    element: Option<ElementWaitOutcome>,
}

impl ScrollRunState {
    pub fn new(request: ScrollRequest) -> Self {
        let direction = if request.direction == ScrollDirection::Auto { None } else { Some(request.direction) };
        Self {
            request,
            swipes: 0,
            direction,
            direction_from_target: false,
            reversed_once: false,
            tried_blocked_direction: false,
            tried_central_band: false,
            corrections: 0,
            cover_fallback_used: false,
            reached_end: false,
            next_fraction: ScrollEngine::PAGE_FRACTION,
            last_fraction: ScrollEngine::PAGE_FRACTION,
            last_side: None,
            overshoot_reversals: 0,
            container_id: None,
            container_stable_id: None,
            element: None,
        }
    }

    /// The end of the content in `direction`. Returns `true` to keep going the other way (`auto`
    /// without a seen target, once); otherwise ends the scroll: a page scroll returns, a scroll
    /// until an element fails with `end_of_list`.
    fn handle_end(&mut self) -> TrailResult<bool> {
        self.reached_end = true;
        if self.request.direction == ScrollDirection::Auto
            && !self.direction_from_target
            && !self.reversed_once
            && self.request.until.is_some()
            && let Some(current) = self.direction
        {
            self.reversed_once = true;
            self.reached_end = false;
            self.direction = Some(current.reversed());
            LOG.debug(
                "scroll_end_reverse",
                &[("swipes", LogValue::public(self.swipes)), ("to", LogValue::public(current.reversed().as_str()))],
            );
            return Ok(true);
        }
        if self.request.until.is_none() {
            return Ok(false);
        }
        Err(self.failure(
            TrailErrorCode::TargetNotFound,
            "The list ended without the element coming into view.",
            Some("end_of_list"),
            Vec::new(),
        ))
    }

    /// The target was beyond one edge and, after a swipe, is beyond the opposite one: the swipe
    /// carried it past the screen (a paging carousel snaps a whole page per fling; measured on a
    /// production app's paging carousel: the middle page was never shown). Turn toward it with
    /// half the last swipe, a bounded number of times.
    fn track(&mut self, side: Option<ScrollDirection>) -> TrailResult<()> {
        let Some(side) = side else { return Ok(()) };
        let previous = self.last_side.replace(side);
        if self.swipes == 0 {
            return Ok(());
        }
        let Some(previous) = previous else { return Ok(()) };
        if side != previous.reversed() {
            return Ok(());
        }
        if self.overshoot_reversals >= ScrollEngine::MAXIMUM_OVERSHOOT_REVERSALS {
            return Err(self.failure(
                TrailErrorCode::TargetNotFound,
                "Each swipe carried the element past the screen; it never came into view.",
                Some("overshoot"),
                Vec::new(),
            ));
        }
        self.overshoot_reversals += 1;
        self.direction = Some(side);
        self.direction_from_target = true;
        self.next_fraction = ScrollEngine::MINIMUM_FRACTION.max(self.last_fraction / 2.0);
        LOG.debug(
            "scroll_overshoot",
            &[
                ("swipes", LogValue::public(self.swipes)),
                ("to", LogValue::public(side.as_str())),
                ("fraction", LogValue::public(self.next_fraction)),
            ],
        );
        Ok(())
    }

    fn result(&self, application_id: &str, snapshot: Arc<PerceptionSnapshot>) -> ScrollResult {
        ScrollResult {
            application_id: application_id.to_owned(),
            outcome: ScrollOutcome {
                swipes: self.swipes,
                direction: self.direction.unwrap_or(self.request.direction),
                container_id: self.container_id.clone(),
                reached_end: self.reached_end,
            },
            element: self.element.clone(),
            terminal_snapshot: Some(snapshot),
            screen_reader: None,
        }
    }

    fn failure(
        &self,
        code: TrailErrorCode,
        message: impl Into<String>,
        reason: Option<&str>,
        extra: Vec<TrailErrorDetail>,
    ) -> TrailError {
        let mut error = TrailError::new(code, message);
        if let Some(reason) = reason {
            error = error.detail("reason", reason);
        }
        error = error
            .detail("swipes", self.swipes.to_string())
            .detail("direction", self.direction.unwrap_or(self.request.direction).as_str());
        if let Some(container_id) = &self.container_id {
            error = error.detail("containerId", container_id.as_str());
        }
        if let Some(element) = &self.element {
            error = error.detail("state", element.state.as_str());
        }
        error.details.extend(extra);
        error
    }

    /// The container for this read: `within`, else the one already scrolled (by `stable_id`), else
    /// the target's scrollable ancestor, else the largest scrollable on screen.
    pub fn container<'s>(
        &mut self,
        snapshot: &'s PerceptionSnapshot,
        target: Option<&PerceptionElement>,
    ) -> TrailResult<Option<&'s PerceptionElement>> {
        if let Some(within) = &self.request.within {
            return match ElementQueryResolver::select(within, snapshot) {
                Selection::Found { position, .. } => {
                    let element = &snapshot.elements[position];
                    self.container_stable_id = Some(element.stable_id.clone());
                    Ok(Some(element))
                }
                Selection::Ambiguous { candidate_count, .. } => Err(self.failure(
                    TrailErrorCode::TargetAmbiguous,
                    "The `within` query matched more than one container.",
                    None,
                    vec![TrailErrorDetail::new("candidateCount", candidate_count.to_string())],
                )),
                Selection::NotFound { .. } => Ok(None),
            };
        }
        if let Some(known) = self.resolved_container(snapshot) {
            return Ok(Some(known));
        }
        // A container the platform names first; then one whose content visibly runs past the
        // screen, which is how a scrolling list looks on the iOS host tree (measured on the native
        // sample: a SwiftUI List is an `AXGroup` with no scroll role).
        let chosen = target
            .and_then(|target| ScrollEngine::scrollable_ancestor(target, snapshot))
            .or_else(|| ScrollEngine::largest_scrollable(snapshot))
            .or_else(|| target.and_then(|target| ScrollEngine::overflowing_ancestor(target, snapshot)))
            .or_else(|| ScrollEngine::largest_overflowing(snapshot))
            // Last: the screen itself, when the app's root holds rows past the edge and no group
            // wraps them (a React Native ScrollView is flat on the iOS host tree: measured on the
            // Expo sample).
            .or_else(|| ScrollEngine::overflowing_root(snapshot));
        if let Some(chosen) = chosen
            && !ScrollEngine::is_scrollable(chosen)
        {
            LOG.debug("scroll_container_by_overflow", &[("role", LogValue::public(chosen.role.as_str()))]);
        }
        self.container_stable_id = chosen.map(|chosen| chosen.stable_id.clone());
        Ok(chosen)
    }

    /// The container without choosing one: the one already scrolled, else the target's
    /// scrollable or overflowing ancestor. Never fails and never records a choice.
    fn known_container<'s>(
        &self,
        snapshot: &'s PerceptionSnapshot,
        target: &PerceptionElement,
    ) -> Option<&'s PerceptionElement> {
        self.resolved_container(snapshot)
            .or_else(|| ScrollEngine::scrollable_ancestor(target, snapshot))
            .or_else(|| ScrollEngine::overflowing_ancestor(target, snapshot))
    }

    /// Follow a blocked scroller into a nested list or back to its parent, unless `within`
    /// pins the choice. Keep the blocked container when no other scroller can continue.
    pub fn container_for_direction<'s>(
        &mut self,
        snapshot: &'s PerceptionSnapshot,
        direction: ScrollDirection,
    ) -> Option<&'s PerceptionElement> {
        let container = self.resolved_container(snapshot)?;
        if !ScrollEngine::can_move(container, direction)
            && self.request.within.is_none()
            && let Some(nested) = ScrollEngine::nested_scroller(container, snapshot, direction)
        {
            self.container_stable_id = Some(nested.stable_id.clone());
            return Some(nested);
        }
        Some(container)
    }

    /// The container already chosen, found again in a new read by its `stable_id`.
    pub fn resolved_container<'s>(&self, snapshot: &'s PerceptionSnapshot) -> Option<&'s PerceptionElement> {
        let stable_id = self.container_stable_id.as_deref()?;
        snapshot.elements.iter().find(|element| element.stable_id == stable_id)
    }
}

/// One run of the algorithm: the request, the device and what the run has seen so far.
struct Run<'a> {
    request: &'a ScrollRequest,
    deadline: u64,
    clock: &'a dyn RuntimeClock,
    surface: &'a dyn ScrollSurface,
    state: ScrollRunState,
    snapshot: Arc<PerceptionSnapshot>,
    previous_frame: Option<ScreenRect>,
    /// Reads made before the first swipe to see whether the screen is still arriving.
    arrival_reads: u32,
}

impl Run<'_> {
    async fn read_fresh(&self) -> TrailResult<Arc<PerceptionSnapshot>> {
        read_fresh(self.surface, self.clock, self.deadline, &self.state).await
    }

    /// One corrective swipe that moves `element` to the middle of the container's clear band.
    /// Returns `true` when it swiped (the caller reads again), `false` when no correction applies
    /// and `must_move` is false. A target that cannot be moved into the clear fails `covered`.
    async fn correct(
        &mut self,
        element: &PerceptionElement,
        covered_by: Option<&str>,
        must_move: bool,
    ) -> TrailResult<bool> {
        let refuse = |state: &ScrollRunState, message: &str| {
            state.failure(
                TrailErrorCode::TargetNotActionable,
                message,
                Some(tap_refusal_reason::COVERED),
                covered_by.map(|cause| vec![TrailErrorDetail::new("cause", cause)]).unwrap_or_default(),
            )
        };
        let snapshot = self.snapshot.clone();
        let band = match self.state.container(&snapshot, Some(element))? {
            Some(container) => ScrollEngine::clear_band(&snapshot, container, element).map(|band| (container, band)),
            None => None,
        };
        let Some((container, band)) = band else {
            // No clear band to aim at: the caller falls back to an ordinary swipe.
            LOG.debug("scroll_correct_no_band", &[("swipes", LogValue::public(self.state.swipes))]);
            return Ok(false);
        };
        let scroll_axis = ScrollEngine::axis(&self.state);
        let gesture = (self.state.corrections < ScrollEngine::MAXIMUM_CORRECTIONS)
            .then(|| {
                ScrollEngine::correction(
                    &element.frame_in_screen_points,
                    &band,
                    scroll_axis,
                    &snapshot.geometry.viewport_in_screen_points,
                )
            })
            .flatten();
        let Some(gesture) = gesture else {
            if must_move {
                return Err(refuse(
                    &self.state,
                    "The element sits under something drawn on top of it, and scrolling does not bring it into the \
                     clear.",
                ));
            }
            return Ok(false);
        };
        let before = ScrollEngine::signature(container, &snapshot);
        LOG.debug(
            "scroll_correct",
            &[
                ("swipes", LogValue::public(self.state.swipes)),
                ("corrections", LogValue::public(self.state.corrections)),
            ],
        );
        let settled = self.surface.swipe(gesture, &snapshot).await?;
        self.state.swipes += 1;
        self.state.corrections += 1;
        self.state.container_id = Some(container.element_id.clone());
        self.snapshot = match settled {
            Some(settled) => settled,
            None => self.read_fresh().await?,
        };
        self.previous_frame = None;
        // A list whose accessibility tree does not follow its scroll (a virtualized list drawn by a
        // cross-platform toolkit) leaves the signature as it was while the pixels moved: when the
        // swipe left the pixels different, the content moved.
        if self.unchanged(&before, &self.snapshot) && !self.surface.swipe_moved_pixels().await {
            let second = self.read_fresh().await?;
            self.snapshot = second.clone();
            if self.unchanged(&before, &second) {
                // The list cannot move further (its end): the element stays where it is.
                if must_move {
                    return Err(refuse(
                        &self.state,
                        "The element sits under something drawn on top of it at the end of the list.",
                    ));
                }
                return Ok(false);
            }
        }
        Ok(true)
    }

    /// The chosen container is in `snapshot` and shows what it showed before the swipe.
    fn unchanged(&self, before: &[String], snapshot: &PerceptionSnapshot) -> bool {
        self.state
            .resolved_container(snapshot)
            .is_some_and(|container| ScrollEngine::signature(container, snapshot) == before)
    }

    /// Whether the screen may still be on its way in, so the first swipe has to wait: reads it
    /// again and compares. A scroll asked right after a tap can read the screen being left, or the
    /// new one half drawn; swiping on that read carries the new screen past an element it was
    /// already showing.
    async fn is_arriving(&mut self) -> TrailResult<bool> {
        if self.state.swipes > 0 || self.arrival_reads >= ScrollEngine::MAXIMUM_ARRIVAL_READS {
            return Ok(false);
        }
        self.arrival_reads += 1;
        let wake = self.deadline.min(self.clock.now().wrapping_add(ScrollEngine::STALE_READ_PAUSE_NANOSECONDS));
        self.clock.sleep_until(wake).await;
        let again = self.read_fresh().await?;
        let changed = !ScrollEngine::same_screen(&self.snapshot, &again);
        self.snapshot = again;
        if changed {
            LOG.debug("scroll_screen_arriving", &[("reads", LogValue::public(self.arrival_reads))]);
        } else {
            self.arrival_reads = ScrollEngine::MAXIMUM_ARRIVAL_READS;
        }
        Ok(true)
    }

    async fn run(mut self, application_id: &str) -> TrailResult<ScrollResult> {
        loop {
            if self.clock.now() >= self.deadline {
                return Err(self.state.failure(
                    TrailErrorCode::Timeout,
                    "The scroll ran out of time.",
                    Some("timeout"),
                    Vec::new(),
                ));
            }

            let mut snapshot = self.snapshot.clone();
            let mut target: Option<usize> = None;
            if let Some(condition) = &self.request.until {
                let sighting = ElementSighting::perception(&condition.query, &snapshot);
                let mut verdict = ElementWaitEvaluator::evaluate(&sighting, condition, self.previous_frame.as_ref());
                self.previous_frame = sighting
                    .element()
                    .filter(|element| element.on_screen)
                    .and_then(|element| element.frame_in_screen_points);
                let mut covered_by: Option<String> = None;
                let mut under_screen = false;
                if verdict.needs_coverage
                    && let Some(cause) = &sighting.tree_covered_by
                {
                    let covered = ElementCoverage::Covered { cause: cause.clone() };
                    (verdict, covered_by) = ElementWaitEvaluator::applying(Some(&covered), verdict);
                } else if verdict.needs_coverage
                    && let Some(grounding) = &sighting.grounding
                {
                    match self.surface.probe_coverage((**grounding).clone()).await {
                        Ok(coverage) => {
                            under_screen = coverage == Some(ElementCoverage::UnderScreen);
                            (verdict, covered_by) = ElementWaitEvaluator::applying(coverage.as_ref(), verdict)
                        }
                        // Same rule as the element wait: an unanswered probe proves nothing.
                        Err(error) => {
                            LOG.debug("scroll_coverage_failed", &[("error", LogValue::private(error.code.as_str()))]);
                        }
                    }
                }
                self.state.element = Some(ElementWaitOutcome {
                    until: condition.until,
                    satisfied: verdict.satisfied,
                    state: verdict.state,
                    matched_by: sighting.matched_by,
                    text_matched_by: verdict.text_matched_by,
                    candidate_count: sighting.candidate_count(),
                    element: sighting.element().cloned(),
                    covered_by: covered_by.clone(),
                    system_owner: (verdict.state == ElementWaitState::SystemOverlay)
                        .then(|| sighting.system_overlay_owner.clone())
                        .flatten(),
                });
                if under_screen {
                    // A swipe would land on the screen over the list. It leaves by itself.
                    let wake =
                        self.deadline.min(self.clock.now().wrapping_add(ScrollEngine::STALE_READ_PAUSE_NANOSECONDS));
                    self.clock.sleep_until(wake).await;
                    if self.clock.now() >= self.deadline {
                        return Err(self.state.failure(
                            TrailErrorCode::TargetNotActionable,
                            "Another screen covers the element and did not leave in time.",
                            Some(tap_refusal_reason::COVERED),
                            vec![TrailErrorDetail::new("cause", TapHitTest::SCREEN_COVER)],
                        ));
                    }
                    self.snapshot = self.read_fresh().await?;
                    continue;
                }
                if verdict.satisfied || verdict.state == ElementWaitState::Present {
                    // A row can have a point on the screen but outside its list. Centre a clipped
                    // row at most once, then check the touch recipient again.
                    if self.state.corrections == 0
                        && let Selection::Found { position, .. } =
                            ElementQueryResolver::select(&condition.query, &snapshot)
                        && self.needs_centring(&snapshot, &snapshot.elements[position])
                    {
                        match self.correct(&snapshot.elements[position], None, false).await {
                            Ok(true) => continue,
                            Ok(false) => {}
                            Err(error) => {
                                if !verdict.satisfied {
                                    return Err(error);
                                }
                                LOG.debug("scroll_centre_failed", &[("error", LogValue::private(error.code.as_str()))]);
                            }
                        }
                        snapshot = self.snapshot.clone();
                    }
                    if verdict.satisfied {
                        return Ok(self.state.result(application_id, self.snapshot.clone()));
                    }
                }
                match verdict.state {
                    ElementWaitState::Ambiguous => {
                        return Err(self.state.failure(
                            TrailErrorCode::TargetAmbiguous,
                            "The element query matched more than one live element; scrolling cannot pick one.",
                            None,
                            vec![TrailErrorDetail::new("candidateCount", sighting.candidate_count().to_string())],
                        ));
                    }
                    ElementWaitState::Disabled => {
                        return Err(self.state.failure(
                            TrailErrorCode::TargetNotActionable,
                            "The element is on screen but disabled; scrolling cannot enable it.",
                            Some(tap_refusal_reason::NOT_HITTABLE),
                            vec![TrailErrorDetail::new("cause", "disabled")],
                        ));
                    }
                    ElementWaitState::TextMismatch => {
                        return Err(self.state.failure(
                            TrailErrorCode::TargetNotFound,
                            "The element is on screen, but its text is not the one asked for.",
                            Some("text_mismatch"),
                            Vec::new(),
                        ));
                    }
                    ElementWaitState::Present => {
                        // Poll an unconfirmed hit without spinning or swiping past the row.
                        let wake = self
                            .deadline
                            .min(self.clock.now().wrapping_add(ScrollEngine::STALE_READ_PAUSE_NANOSECONDS));
                        self.clock.sleep_until(wake).await;
                        self.snapshot = self.read_fresh().await?;
                        continue;
                    }
                    ElementWaitState::Moving => {
                        self.snapshot = self.read_fresh().await?;
                        continue;
                    }
                    ElementWaitState::Covered | ElementWaitState::Offscreen => {
                        // Seen but not reachable: under a bar, or cut by an edge (its touch point
                        // past it). Bring it into the clear by its own geometry instead of another
                        // page.
                        if let Selection::Found { position, .. } =
                            ElementQueryResolver::select(&condition.query, &snapshot)
                            && (verdict.state == ElementWaitState::Covered
                                || sighting.element().is_some_and(|element| element.on_screen))
                        {
                            let covered = verdict.state == ElementWaitState::Covered;
                            if self.correct(&snapshot.elements[position], covered_by.as_deref(), covered).await? {
                                continue;
                            }
                            snapshot = self.snapshot.clone();
                            if covered && self.state.cover_fallback_used {
                                return Err(self.state.failure(
                                    TrailErrorCode::TargetNotActionable,
                                    "The element came into view under something drawn on top of it.",
                                    Some(tap_refusal_reason::COVERED),
                                    covered_by
                                        .map(|cause| vec![TrailErrorDetail::new("cause", cause)])
                                        .unwrap_or_default(),
                                ));
                            }
                            // One ordinary swipe in the scroll's direction before giving up.
                            if covered {
                                self.state.cover_fallback_used = true;
                            }
                        }
                    }
                    // A system surface over the app (`systemOverlay`) scrolls like not found: the
                    // surface's own long content may be what the agent scrolls.
                    ElementWaitState::NotFound | ElementWaitState::SystemOverlay | ElementWaitState::Actionable => {}
                }
                if verdict.state == ElementWaitState::NotFound && self.is_arriving().await? {
                    continue;
                }
                if let Selection::Found { position, .. } = ElementQueryResolver::select(&condition.query, &snapshot) {
                    target = Some(position);
                    self.state.track(ScrollEngine::offscreen_side(&snapshot.elements[position], &snapshot))?;
                }
            } else if self.state.swipes >= 1 {
                return Ok(self.state.result(application_id, self.snapshot.clone()));
            }

            let target = target.map(|position| &snapshot.elements[position]);
            let Some(container) = self.state.container(&snapshot, target)? else {
                let message = if self.request.within.is_none() {
                    "Nothing on screen scrolls; Trail does not swipe blind. Name the container with `within`."
                } else {
                    "The `within` container is not in the tree."
                };
                return Err(self.state.failure(TrailErrorCode::ScrollContainerNotFound, message, None, Vec::new()));
            };
            if self.state.direction.is_none() {
                self.state.direction =
                    Some(ScrollEngine::auto_direction(target, &snapshot).unwrap_or(ScrollDirection::Down));
                self.state.direction_from_target = target.is_some();
            }
            let direction = self.state.direction.unwrap_or(ScrollDirection::Down);

            let container = self.state.container_for_direction(&snapshot, direction).unwrap_or(container);

            // Android tells the end before any swipe: the container drops the scroll action. A list
            // that never exposes the action (a virtualized calendar drawn by a cross-platform
            // toolkit) tells it wrongly, so a direction the caller named is tried once: the swipe
            // that follows moves the content or, by the check below, proves the end.
            if !ScrollEngine::can_move(container, direction) {
                if self.request.direction != ScrollDirection::Auto && !self.state.tried_blocked_direction {
                    self.state.tried_blocked_direction = true;
                } else {
                    if self.state.handle_end()? {
                        continue;
                    }
                    return Ok(self.state.result(application_id, self.snapshot.clone()));
                }
            }
            if self.state.swipes >= self.request.max_swipes {
                return Err(self.state.failure(
                    TrailErrorCode::TargetNotFound,
                    format!("The element did not come into view within {} swipes.", self.request.max_swipes),
                    Some("max_swipes"),
                    Vec::new(),
                ));
            }

            let Some(gesture) = ScrollEngine::gesture(
                &ScrollEngine::frame_above_keyboard(container, &snapshot),
                &snapshot.geometry.viewport_in_screen_points,
                direction,
                self.state.next_fraction,
                self.state.tried_central_band,
            ) else {
                return Err(self.state.failure(
                    TrailErrorCode::ScrollContainerNotFound,
                    "The scroll container has no visible area to swipe in.",
                    Some("container_offscreen"),
                    Vec::new(),
                ));
            };
            let before = ScrollEngine::signature(container, &snapshot);
            let container_id = container.element_id.clone();
            self.state.last_fraction = self.state.next_fraction;
            self.state.next_fraction = ScrollEngine::PAGE_FRACTION;
            let settled = self.surface.swipe(gesture, &snapshot).await?;
            self.state.swipes += 1;
            self.state.container_id = Some(container_id);
            self.snapshot = match settled {
                Some(settled) => settled,
                None => self.read_fresh().await?,
            };
            self.previous_frame = None;

            // iOS and the fallback: a swipe that moved nothing means the end. One more read
            // corroborates it, so a slow frame is not taken for the end. A list whose
            // accessibility tree does not follow its scroll (a virtualized list drawn by a
            // cross-platform toolkit) leaves the signature as it was while the pixels moved: when
            // the swipe left the pixels different, the content moved.
            if self.unchanged(&before, &self.snapshot) && !self.surface.swipe_moved_pixels().await {
                // The end is not proven by one band: a fixed bar over the first one would have
                // eaten the finger. Try once through the central band before giving up.
                if !self.state.tried_central_band {
                    self.state.tried_central_band = true;
                    self.state.swipes -= 1;
                    continue;
                }
                let second = self.read_fresh().await?;
                let ended = self.unchanged(&before, &second);
                self.snapshot = second;
                if ended {
                    if self.state.handle_end()? {
                        continue;
                    }
                    return Ok(self.state.result(application_id, self.snapshot.clone()));
                }
            }
        }
    }

    /// Whether a target with a point on screen sits outside the clear band of its list while it
    /// fits in it: a clipped row worth one centring swipe.
    fn needs_centring(&self, snapshot: &PerceptionSnapshot, element: &PerceptionElement) -> bool {
        let Some(container) = self.state.known_container(snapshot, element) else { return false };
        let Some(band) = ScrollEngine::clear_band(snapshot, container, element) else { return false };
        let axis = ScrollEngine::axis(&self.state);
        !band.holds(&element.frame_in_screen_points, axis) && band.fits(&element.frame_in_screen_points, axis)
    }
}

/// Reads until the screen can be read or the deadline passes: a screen on its way to another one
/// cannot, and says nothing about the list. A failure that lasts until the deadline is returned.
async fn read_fresh(
    surface: &dyn ScrollSurface,
    clock: &dyn RuntimeClock,
    deadline: u64,
    state: &ScrollRunState,
) -> TrailResult<Arc<PerceptionSnapshot>> {
    let mut interrupted = None;
    loop {
        if clock.now() >= deadline {
            if let Some(error) = interrupted {
                return Err(error);
            }
            return Err(state.failure(
                TrailErrorCode::Timeout,
                "The scroll ran out of time.",
                Some("timeout"),
                Vec::new(),
            ));
        }
        match surface.read().await {
            Ok(snapshot) => return Ok(snapshot),
            // Someone's input ran during the read; it says nothing about the list.
            Err(error) if error.code == TrailErrorCode::ObservationStale => {
                LOG.debug("scroll_read_stale", &[("swipes", LogValue::public(state.swipes))]);
                interrupted = None;
            }
            Err(error) if error.is_transient_read_failure() => {
                LOG.debug(
                    "scroll_read_interrupted",
                    &[("swipes", LogValue::public(state.swipes)), ("error", LogValue::error(&error))],
                );
                interrupted = Some(error);
            }
            Err(error) => return Err(error),
        }
        let wake = deadline.min(clock.now().wrapping_add(ScrollEngine::STALE_READ_PAUSE_NANOSECONDS));
        clock.sleep_until(wake).await;
    }
}

fn elements_by_id(snapshot: &PerceptionSnapshot) -> HashMap<&str, &PerceptionElement> {
    let mut by_id = HashMap::with_capacity(snapshot.elements.len());
    for element in &snapshot.elements {
        // The first element with an id keeps it.
        by_id.entry(element.element_id.as_str()).or_insert(element);
    }
    by_id
}

/// The first item with the greatest key: ties keep document order.
fn first_greatest<T, K: PartialOrd>(items: impl IntoIterator<Item = T>, key: impl Fn(&T) -> K) -> Option<T> {
    let mut best: Option<(T, K)> = None;
    for item in items {
        let item_key = key(&item);
        if best.as_ref().is_none_or(|(_, best_key)| *best_key < item_key) {
            best = Some((item, item_key));
        }
    }
    best.map(|(item, _)| item)
}

fn clamp(value: f64, lower: f64, upper: f64) -> f64 {
    lower.max(upper.min(value))
}

fn normalized(point: (f64, f64), viewport: &ScreenRect) -> Option<NormalizedPoint> {
    NormalizedPoint::new(
        ((point.0 - viewport.x) / viewport.width).clamp(0.0, 1.0),
        ((point.1 - viewport.y) / viewport.height).clamp(0.0, 1.0),
    )
    .ok()
}

fn line(element: &PerceptionElement) -> String {
    let frame = &element.frame_in_screen_points;
    [
        element.role.as_str().to_owned(),
        element.accessibility_identifier.clone().unwrap_or_default(),
        element.label.clone().unwrap_or_default(),
        element.value.clone().unwrap_or_default(),
        (frame.x.round() as i64).to_string(),
        (frame.y.round() as i64).to_string(),
        (frame.width.round() as i64).to_string(),
        (frame.height.round() as i64).to_string(),
    ]
    .join("\u{1F}")
}

fn contains_centre(frame: &ScreenRect, other: &ScreenRect) -> bool {
    let x = other.x + other.width / 2.0;
    let y = other.y + other.height / 2.0;
    x >= frame.x && x <= frame.x + frame.width && y >= frame.y && y <= frame.y + frame.height
}

fn visible_area(frame: &ScreenRect, viewport: &ScreenRect) -> f64 {
    let width = (frame.x + frame.width).min(viewport.x + viewport.width) - frame.x.max(viewport.x);
    let height = (frame.y + frame.height).min(viewport.y + viewport.height) - frame.y.max(viewport.y);
    if width > 0.0 && height > 0.0 { width * height } else { 0.0 }
}
