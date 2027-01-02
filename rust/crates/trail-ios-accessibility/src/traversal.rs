//! The walk that turns one root element into the node list, in platform pre-order.

use std::collections::{BTreeMap, HashSet};
use std::time::Duration;

use trail_base::TrailResult;
use trail_ios_shared::IosAccessibilityRoles;
use trail_logging::LogValue;
use trail_runtime::{PerceptionRole, ScreenGeometry, ScreenPoint, ScreenRect};
use trail_tools::{AccessibilityNode, accessibility_limits};

use crate::elements::{AccessibilityElements, Captures, TREE_LOG};
use crate::hit_geometry::{hit_test_display_id, hit_test_point};
use crate::inspecting::IosSimulatorAccessibilityTreeReport;
use crate::tree_view::{IosAccessibilitySliderPlace, IosAccessibilityTreeView, IosAccessibilityWholeContext};

const PROBE_STEP: f64 = 44.0;

/// One allowance for the whole optional check, without the waits for the translator's turn.
const EMPTY_APP_PROBE_TIMEOUT: Duration = Duration::from_millis(100);

/// Where one read spent its recovery probes and what they found, per container role. Debug
/// diagnostics for the cost of a read; never part of the tree.
#[derive(Debug, Default)]
pub(crate) struct RecoveryLedger {
    pub recovered: usize,
    /// Containers, probes and recovered elements by role.
    by_role: BTreeMap<String, (usize, usize, usize)>,
}

impl RecoveryLedger {
    fn record(&mut self, role: &str, probes: usize, recovered: usize) {
        self.recovered += recovered;
        let entry = self.by_role.entry(role.to_owned()).or_default();
        entry.0 += 1;
        entry.1 += probes;
        entry.2 += recovered;
    }

    pub fn summary(&self) -> String {
        self.by_role
            .iter()
            .map(|(role, (containers, probes, recovered))| format!("{role}:{containers}c/{probes}p/{recovered}r"))
            .collect::<Vec<_>>()
            .join(",")
    }
}

/// What a node hands down to its children.
#[derive(Debug, Clone, Default)]
struct Placement {
    depth: usize,
    parent_index: Option<usize>,
    parent_role: Option<String>,
    parent_frame: Option<ScreenRect>,
    parent_content_frame: Option<ScreenRect>,
    inside_whole: bool,
    whole_label: Option<String>,
    whole_identified: bool,
}

impl Placement {
    /// A node found by probing: nothing of its container's wholeness or boxes applies to it.
    fn found_by_probe(depth: usize, parent_index: usize) -> Self {
        Self { depth, parent_index: Some(parent_index), ..Self::default() }
    }
}

pub(crate) struct Traversal<'a, S: AccessibilityElements> {
    pub source: &'a mut S,
    pub captures: &'a mut Captures<S::Element>,
    pub geometry: ScreenGeometry,
    pub remaining_probes: usize,
    pub truncation: Option<&'static str>,
    pub external_control: bool,
    pub recovery: RecoveryLedger,
    pub nodes: Vec<AccessibilityNode>,
    pub process_ids: Vec<Option<i32>>,
    path: HashSet<usize>,
    emitted: HashSet<usize>,
    foreign: Vec<S::Element>,
}

impl<'a, S: AccessibilityElements> Traversal<'a, S> {
    pub fn new(
        source: &'a mut S,
        captures: &'a mut Captures<S::Element>,
        geometry: ScreenGeometry,
        probe_budget: usize,
    ) -> Self {
        Self {
            source,
            captures,
            geometry,
            remaining_probes: probe_budget,
            truncation: None,
            external_control: false,
            recovery: RecoveryLedger::default(),
            nodes: Vec::new(),
            process_ids: Vec::new(),
            path: HashSet::new(),
            emitted: HashSet::new(),
            foreign: Vec::new(),
        }
    }

    pub fn into_report(self) -> IosSimulatorAccessibilityTreeReport {
        IosSimulatorAccessibilityTreeReport {
            root_process_id: self.process_ids.first().copied().flatten(),
            nodes: self.nodes,
            process_ids: self.process_ids,
            truncation_reason: self.truncation.map(str::to_owned),
            external_control: self.external_control,
        }
    }

    pub fn read(&mut self, root: &S::Element) -> TrailResult<()> {
        self.serialize(root, Placement::default())?;
        // Other processes' elements found by probing (the status bar) hang from the root, last
        // in pre-order: drawn over the app, never inside the group that was probed.
        while !self.nodes.is_empty() && !self.foreign.is_empty() {
            for element in std::mem::take(&mut self.foreign) {
                if self.emitted.contains(&self.source.identity(&element)) {
                    continue;
                }
                self.serialize(&element, Placement::found_by_probe(1, 0))?;
            }
        }
        if let Some((frame, own)) = self.empty_application()
            && let Err(error) = self.probe_empty_application(frame, own)
        {
            self.source.check_cancelled()?;
            TREE_LOG.debug(
                "Could not check for an external control over the empty application",
                &[("cause", LogValue::error(&error))],
            );
        }
        Ok(())
    }

    fn serialize(&mut self, element: &S::Element, placement: Placement) -> TrailResult<()> {
        self.source.check_cancelled()?;
        if placement.depth > accessibility_limits::MAXIMUM_DEPTH {
            self.truncation.get_or_insert("depth_limit");
            return Ok(());
        }
        if self.nodes.len() >= accessibility_limits::MAXIMUM_NODE_COUNT {
            self.truncation.get_or_insert("node_limit");
            return Ok(());
        }

        let identity = self.source.identity(element);
        if self.emitted.contains(&identity) || !self.path.insert(identity) {
            return Ok(());
        }
        let result = self.walk(element, identity, placement);
        self.path.remove(&identity);
        result
    }

    fn walk(&mut self, element: &S::Element, identity: usize, placement: Placement) -> TrailResult<()> {
        let view = self.captures.view;
        self.captures.capture(self.source, element)?;
        self.emitted.insert(identity);
        let captured = self.captures.at(identity)?;
        if view.is_scroll_indicator(IosAccessibilitySliderPlace {
            role: captured.role.as_deref(),
            identifier: captured.identifier.as_deref(),
            frame: captured.frame,
            parent_role: placement.parent_role.as_deref(),
            parent_frame: placement.parent_frame,
            content_frame: placement.parent_content_frame,
        }) {
            return Ok(());
        }
        let (role, frame, children) = (captured.role.clone(), captured.frame, captured.children.clone());
        // A part of a whole element (its label text, its icon) is walked for the controls it may
        // hold but not kept: they hang from the nearest kept ancestor.
        let kept = view.keeps(
            captured.role.as_deref(),
            captured.label.as_deref(),
            captured.identifier.as_deref(),
            IosAccessibilityWholeContext {
                inside_whole: placement.inside_whole,
                whole_label: placement.whole_label.as_deref(),
                whole_identified: placement.whole_identified,
            },
        );
        if !kept {
            let content = self.content_frame(&children)?;
            let below = Placement {
                parent_role: role,
                parent_frame: frame,
                parent_content_frame: content,
                inside_whole: true,
                ..placement
            };
            for child in &children {
                self.serialize(child, below.clone())?;
            }
            return Ok(());
        }

        let captured = self.captures.at(identity)?;
        let index = self.nodes.len();
        let node = captured.node(index, placement.parent_index, placement.depth)?;
        let process_id = captured.process_id;
        let makes_whole = view.makes_whole(captured.role.as_deref(), captured.label.as_deref());
        let whole_label = if makes_whole { captured.label.clone() } else { placement.whole_label };
        let whole_identified = if makes_whole {
            captured.identifier.as_deref().is_some_and(|identifier| !identifier.is_empty())
        } else {
            placement.whole_identified
        };
        self.nodes.push(node);
        self.process_ids.push(process_id);
        let depth = placement.depth + 1;
        let content = self.content_frame(&children)?;
        let below = Placement {
            depth,
            parent_index: Some(index),
            parent_role: role.clone(),
            parent_frame: frame,
            parent_content_frame: content,
            inside_whole: placement.inside_whole || makes_whole,
            whole_label,
            whole_identified,
        };
        for child in &children {
            self.serialize(child, below.clone())?;
        }
        // The children just serialized are in the cache: their frames are where nothing is
        // missing, so the recovery grid skips them.
        let known_child_frames: Vec<ScreenRect> = children
            .iter()
            .filter_map(|child| self.captures.elements.get(&self.source.identity(child))?.frame)
            .collect();
        for recovered in self.recovered_children(identity, &known_child_frames)? {
            // A hit that belongs to another process is not this container's child: probing a
            // full-screen group lands on SpringBoard's status bar, drawn over the app (measured
            // in Settings). It joins the root after the traversal. Web content is the exception:
            // a web area's children live in the WebContent process.
            let recovered_identity = self.source.identity(&recovered);
            let hit_process = self.captures.elements.get(&recovered_identity).and_then(|hit| hit.process_id);
            let container = self.captures.at(identity)?;
            // So is the automation view's empty container that only another process fills (a
            // web view): the gate let it be probed for exactly that content.
            let fills_other_process = container.frame.is_some_and(|frame| {
                view.probes_empty_container(
                    container.role.as_deref(),
                    container.children.len(),
                    frame,
                    self.geometry.viewport_in_screen_points,
                )
            });
            let foreign = matches!((hit_process, container.process_id), (Some(hit), Some(own)) if hit != own);
            if foreign && container.role.as_deref() != Some("AXWebArea") && !fills_other_process {
                if !self.foreign.iter().any(|element| self.source.identity(element) == recovered_identity) {
                    self.foreign.push(recovered);
                }
                continue;
            }
            self.serialize(&recovered, Placement::found_by_probe(depth, index))?;
        }
        Ok(())
    }

    /// The box an element's children other than sliders fill, for the scroll-indicator rule: a
    /// scroll area may report a frame reaching past its content (a carousel with the keyboard up
    /// reads 372 pt high for 72 pt of cards). The children are captured anyway right after; the
    /// cache makes this free. Only the automation view asks.
    fn content_frame(&mut self, children: &[S::Element]) -> TrailResult<Option<ScreenRect>> {
        if self.captures.view != IosAccessibilityTreeView::Automation || children.len() <= 1 {
            return Ok(None);
        }
        let (mut min_x, mut min_y) = (f64::INFINITY, f64::INFINITY);
        let (mut max_x, mut max_y) = (f64::NEG_INFINITY, f64::NEG_INFINITY);
        for child in children {
            let captured = self.captures.captured(self.source, child)?;
            let Some(frame) = captured.frame.filter(|_| captured.role.as_deref() != Some("AXSlider")) else {
                continue;
            };
            min_x = min_x.min(frame.x);
            min_y = min_y.min(frame.y);
            max_x = max_x.max(frame.x + frame.width);
            max_y = max_y.max(frame.y + frame.height);
        }
        if !(min_x < max_x && min_y < max_y) {
            return Ok(None);
        }
        Ok(ScreenRect::new(min_x, min_y, max_x - min_x, max_y - min_y)
            .inspect_err(|error| {
                // The children's frames gave no valid box: the indicator rule uses the parent's
                // edge.
                TREE_LOG.debug(
                    "Content frame of the children rejected",
                    &[("children", LogValue::public(children.len())), ("cause", LogValue::error(error))],
                );
            })
            .ok())
    }

    /// The element at an upright viewport point, captured.
    fn probe(&mut self, x: f64, y: f64) -> TrailResult<Option<S::Element>> {
        let point = ScreenPoint::new(x, y)?;
        self.source.element_at(hit_test_point(point, &self.geometry), hit_test_display_id(&self.geometry))
    }

    /// Whether the automation view's one probe at the centre of an empty container finds
    /// something of another process inside it.
    fn drawn_by_another_process(
        &mut self,
        centre: (f64, f64),
        frame: ScreenRect,
        own_process: Option<i32>,
    ) -> TrailResult<bool> {
        let Some(candidate) = self.probe(centre.0, centre.1)? else { return Ok(false) };
        let hit = self.captures.captured(self.source, &candidate)?;
        Ok(matches!(
            (hit.process_id, own_process, hit.frame),
            (Some(hit_process), Some(own), Some(hit_frame))
                if hit_process != own && hit_frame.width * hit_frame.height < frame.width * frame.height
        ))
    }

    /// A remote sheet may leave only full-screen layout groups under the application.
    /// Decide once after recovery so content in any branch rules out the extra probes.
    fn empty_application(&self) -> Option<(ScreenRect, i32)> {
        if self.captures.view != IosAccessibilityTreeView::Automation || self.truncation.is_some() {
            return None;
        }
        let (root, descendants) = self.nodes.split_first()?;
        let own = self.process_ids.first().copied().flatten().filter(|pid| *pid > 0)?;
        let frame = root.frame_in_screen_points?;
        if root.role.as_deref() != Some("AXApplication") || !descendants.iter().all(|node| empty_group(node, frame)) {
            return None;
        }
        Some((frame, own))
    }

    /// Check both ends of the title bar and the centre and bottom of the screen.
    /// A button may also belong to embedded web content. Only report what the hit proves.
    fn probe_empty_application(&mut self, frame: ScreenRect, own: i32) -> TrailResult<()> {
        let Some(budget) = self.source.request_budget() else { return Ok(()) };
        let _limit = budget.limit(EMPTY_APP_PROBE_TIMEOUT);
        let expired = || budget.remaining(EMPTY_APP_PROBE_TIMEOUT).is_zero();
        let viewport = self.geometry.viewport_in_screen_points;
        for (u, v) in [(0.88, 0.095), (0.09, 0.095), (0.5, 0.5), (0.5, 0.9)] {
            let point = (viewport.x + u * viewport.width, viewport.y + v * viewport.height);
            self.source.check_cancelled()?;
            if self.remaining_probes == 0 || expired() {
                break;
            }
            if !contains(&frame, point) {
                continue;
            }
            self.remaining_probes -= 1;
            let candidate = self.probe(point.0, point.1)?;
            self.source.check_cancelled()?;
            let Some(candidate) = candidate else { continue };
            if expired() || !self.source.process_id(&candidate).is_some_and(|pid| pid > 0 && pid != own) {
                continue;
            }
            let bounds = crate::elements::button_frame(self.source, &candidate)?;
            self.source.check_cancelled()?;
            if let Some(bounds) = bounds
                && contains(&bounds, point)
                && bounds.width * bounds.height < frame.width * frame.height
                && !expired()
            {
                // The app may have changed between reading the root and hitting the button.
                let frontmost = self.source.frontmost_process_id()?;
                self.source.check_cancelled()?;
                self.external_control = !expired() && frontmost == Some(own);
                break;
            }
        }
        Ok(())
    }

    fn recovered_children(
        &mut self,
        identity: usize,
        known_child_frames: &[ScreenRect],
    ) -> TrailResult<Vec<S::Element>> {
        let view = self.captures.view;
        let element = self.captures.at(identity)?;
        let Some(frame) = element.frame else { return Ok(Vec::new()) };
        let (role, child_count, own_process) = (element.role.clone(), element.children.len(), element.process_id);
        let viewport = self.geometry.viewport_in_screen_points;
        let minimum_x = frame.x.max(viewport.x);
        let minimum_y = frame.y.max(viewport.y);
        let maximum_x = (frame.x + frame.width).min(viewport.x + viewport.width);
        let maximum_y = (frame.y + frame.height).min(viewport.y + viewport.height);
        if view.recovers_children_by_probing() {
            if !should_probe(role.as_deref(), child_count) {
                return Ok(Vec::new());
            }
        } else {
            if !view.probes_empty_container(role.as_deref(), child_count, frame, viewport) {
                return Ok(Vec::new());
            }
            // React Native and Maps draw plenty of big empty groups (backdrops, blur, the map):
            // one probe at the centre of its visible part says whether another process (WebKit's
            // WebContent) draws there; only then is the grid worth its cost (measured on a React
            // Native app: 243 ms → 1.5 s with a grid on every empty group). The probe is
            // optional: a failure skips it, never the read.
            if self.remaining_probes == 0 {
                return Ok(Vec::new());
            }
            self.remaining_probes -= 1;
            let centre = ((minimum_x + maximum_x) / 2.0, (minimum_y + maximum_y) / 2.0);
            match self.drawn_by_another_process(centre, frame, own_process) {
                Ok(true) => {}
                Ok(false) => return Ok(Vec::new()),
                Err(error) => {
                    self.source.check_cancelled()?;
                    TREE_LOG.debug(
                        "Probe at the centre of an empty container failed; reading on without it",
                        &[
                            ("role", LogValue::private(role.as_deref().unwrap_or("?"))),
                            ("cause", LogValue::error(&error)),
                        ],
                    );
                    return Ok(Vec::new());
                }
            }
        }

        if !(maximum_x > minimum_x && maximum_y > minimum_y) {
            return Ok(Vec::new());
        }
        if self.remaining_probes == 0 {
            self.truncation.get_or_insert("probe_limit");
            return Ok(Vec::new());
        }

        // The automation view's gate above already probed the centre.
        let mut points = Vec::new();
        if view.recovers_children_by_probing() {
            points.push(((minimum_x + maximum_x) / 2.0, (minimum_y + maximum_y) / 2.0));
        }
        let mut y = minimum_y + (PROBE_STEP / 2.0).min((maximum_y - minimum_y) / 2.0);
        while y < maximum_y {
            let mut x = minimum_x + (PROBE_STEP / 2.0).min((maximum_x - minimum_x) / 2.0);
            while x < maximum_x {
                points.push((x, y));
                x += PROBE_STEP;
            }
            y += PROBE_STEP;
        }

        // A point inside a child the tree already gave can only answer that child (or its own
        // content, recovered when that child is serialized): probing it is pure cost. Measured
        // ~600 ms per read on a SwiftUI list whose rows were all vended, against ~25 ms for the
        // plain traversal. Gaps between children keep being probed, which is where children
        // vended by index (Apple Maps) hide. The grid keeps every point, so a point has the same
        // index on every read of this frame whatever its children's frames are; the ones inside a
        // known child are passed over.
        let inside_known_child: Vec<bool> =
            points.iter().map(|&point| known_child_frames.iter().any(|frame| contains(frame, point))).collect();
        if inside_known_child.iter().all(|&inside| inside) {
            return Ok(Vec::new());
        }
        let mut recovered = Vec::new();
        let mut recovered_identities = HashSet::new();
        // Frames of the children recovered so far: like the known children above, a point inside
        // one can only answer that child, and a list row spans the whole width (9 grid columns at
        // 44 pt). Skipping them cuts the probes per read.
        let mut recovered_frames: Vec<ScreenRect> = Vec::new();
        let budget_before = self.remaining_probes;
        for (point, inside_known) in points.into_iter().zip(inside_known_child) {
            if inside_known || recovered_frames.iter().any(|frame| contains(frame, point)) {
                continue;
            }
            if self.remaining_probes == 0 {
                // Points left to probe and no budget: children here may be missing.
                self.truncation.get_or_insert("probe_limit");
                break;
            }
            self.remaining_probes -= 1;
            let Some(candidate) = self.probe(point.0, point.1)? else { continue };
            let candidate_identity = self.source.identity(&candidate);
            let hit_frame = self.captures.captured(self.source, &candidate)?.frame;
            // A hit smaller than this container owns every point inside it, whether it is new
            // here or already in the tree (a descendant of another branch): probing there again
            // can only answer the same element. A hit as big as the container is the container
            // (or an ancestor) answering an empty spot, which says nothing about its neighbours.
            if let Some(hit_frame) = hit_frame
                && hit_frame.width * hit_frame.height < frame.width * frame.height
            {
                recovered_frames.push(hit_frame);
            }
            if self.emitted.contains(&candidate_identity) || !recovered_identities.insert(candidate_identity) {
                continue;
            }
            recovered.push(candidate);
        }
        self.recovery.record(role.as_deref().unwrap_or("?"), budget_before - self.remaining_probes, recovered.len());
        Ok(recovered)
    }
}

fn empty_group(node: &AccessibilityNode, app: ScreenRect) -> bool {
    node.role.as_deref() == Some("AXGroup")
        && IosAccessibilityRoles::canonical(node.role.as_deref(), node.subrole.as_deref(), node.traits_raw)
            == PerceptionRole::Other
        && node.heading != Some(true)
        && node.checkable != Some(true)
        && node.selected != Some(true)
        && [&node.label, &node.identifier, &node.value, &node.placeholder, &node.help]
            .into_iter()
            .all(|text| text.as_deref().is_none_or(str::is_empty))
        && node.frame_in_screen_points.is_some_and(|frame| {
            frame.x <= app.x
                && frame.y <= app.y
                && frame.x + frame.width >= app.x + app.width
                && frame.y + frame.height >= app.y + app.height
        })
}

fn contains(frame: &ScreenRect, (x, y): (f64, f64)) -> bool {
    x >= frame.x && x < frame.x + frame.width && y >= frame.y && y < frame.y + frame.height
}

/// The containers the assistive tree may vend only part of. The application root too: it vended
/// neither half of a SwiftUI or UIKit stepper ("Count 1, Increment" answers only a hit-test).
fn should_probe(role: Option<&str>, child_count: usize) -> bool {
    matches!(
        role,
        Some("AXApplication" | "AXGroup" | "AXToolbar" | "AXTabGroup" | "AXList" | "AXScrollArea" | "AXTable")
    ) || (child_count == 0 && matches!(role, Some("AXImage" | "AXUnknown")))
}

#[cfg(test)]
#[path = "traversal_tests.rs"]
mod tests;
