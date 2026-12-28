//! Where a screen reader's cursor sits in the accessibility tree: the match is by geometry only
//! (Trail never guesses by text), and the frame is normalized by the tree's own viewport. Shared
//! by every iOS provider that reads the cursor as a rect in screen points.

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{NormalizedPoint, ScreenRect};

use crate::{AccessibilityNode, AccessibilityTreePayload, NormalizedRect, ScreenReaderCursor};

pub struct ScreenReaderCursorMatch;

impl ScreenReaderCursorMatch {
    /// The tree node under the cursor: the same frame (within 1 point), else the node whose frame
    /// overlaps the cursor's most (VoiceOver pads the frame of some elements), at least 80%.
    pub fn node<'a>(rect: &ScreenRect, nodes: &'a [AccessibilityNode]) -> Option<&'a AccessibilityNode> {
        let exact = nodes.iter().rfind(|node| {
            node.frame_in_screen_points.is_some_and(|frame| {
                (frame.x - rect.x).abs() <= 1.0
                    && (frame.y - rect.y).abs() <= 1.0
                    && (frame.width - rect.width).abs() <= 1.0
                    && (frame.height - rect.height).abs() <= 1.0
            })
        });
        if exact.is_some() {
            return exact;
        }
        let mut best: Option<(&AccessibilityNode, f64)> = None;
        for node in nodes {
            let Some(frame) = node.frame_in_screen_points else {
                continue;
            };
            let width = (frame.x + frame.width).min(rect.x + rect.width) - frame.x.max(rect.x);
            let height = (frame.y + frame.height).min(rect.y + rect.height) - frame.y.max(rect.y);
            if !(width > 0.0 && height > 0.0) {
                continue;
            }
            let union = frame.width * frame.height + rect.width * rect.height - width * height;
            let overlap = if union > 0.0 { width * height / union } else { 0.0 };
            if overlap >= 0.8 && overlap >= best.map_or(0.0, |(_, score)| score) {
                best = Some((node, overlap));
            }
        }
        best.map(|(node, _)| node)
    }

    /// `rect` (screen points) as a fraction of the viewport, clamped to it. `None` when the
    /// viewport has no size. Fails when the clamped values are not a valid `NormalizedRect`.
    pub fn normalized_frame(rect: &ScreenRect, viewport: &ScreenRect) -> TrailResult<Option<NormalizedRect>> {
        if !(viewport.width > 0.0 && viewport.height > 0.0) {
            return Ok(None);
        }
        let clamp = |value: f64| value.clamp(0.0, 1.0);
        let x = clamp((rect.x - viewport.x) / viewport.width);
        let y = clamp((rect.y - viewport.y) / viewport.height);
        NormalizedRect::new(
            x,
            y,
            clamp(rect.width / viewport.width).min(1.0 - x),
            clamp(rect.height / viewport.height).min(1.0 - y),
        )
        .map(Some)
    }

    /// Match in projection order. Tree IDs take precedence over app identifiers,
    /// including when an app uses an identifier that looks like a tree ID.
    pub fn element_position<'a>(
        id: &str,
        nodes: impl IntoIterator<Item = (usize, Option<&'a str>)>,
    ) -> TrailResult<usize> {
        let mut by_identifier = None;
        for (position, (index, identifier)) in nodes.into_iter().enumerate() {
            if format!("e{index}") == id {
                return Ok(position);
            }
            if by_identifier.is_none() && identifier == Some(id) {
                by_identifier = Some(position);
            }
        }
        by_identifier.ok_or_else(|| {
            TrailError::new(TrailErrorCode::TargetNotFound, "No accessibility element has that id on the screen now.")
                .detail("elementId", id)
        })
    }

    /// The point a cursor move to an element aims at: its activation point, else its frame's
    /// centre, normalized by the tree's own viewport. The element is found by the tree's id
    /// (`e<index>`) or its accessibility identifier. One rule for every provider, so the CLI, the
    /// MCP and the Desktop move the cursor to the same place.
    pub fn activation_point(id: &str, tree: &AccessibilityTreePayload) -> TrailResult<NormalizedPoint> {
        let position =
            Self::element_position(id, tree.nodes.iter().map(|node| (node.index, node.identifier.as_deref())))?;
        let node = &tree.nodes[position];
        let viewport = tree.geometry.viewport_in_screen_points;
        let point = node.activation_point_in_screen_points.map(|point| (point.x, point.y)).or_else(|| {
            node.frame_in_screen_points.map(|frame| (frame.x + frame.width / 2.0, frame.y + frame.height / 2.0))
        });
        match point {
            Some((x, y)) if viewport.width > 0.0 && viewport.height > 0.0 => NormalizedPoint::new(
                ((x - viewport.x) / viewport.width).clamp(0.0, 1.0),
                ((y - viewport.y) / viewport.height).clamp(0.0, 1.0),
            ),
            _ => {
                Err(TrailError::new(TrailErrorCode::TargetNotActionable, "The element has no position on the screen.")
                    .detail("elementId", id))
            }
        }
    }

    /// The cursor as the tool reports it: the matched node's own id (`e<index>`), the normalized
    /// frame, and the reader's label and application (the node's fill in what the reader did not
    /// say). A frame that cannot be normalized is left out and reported to `on_unnormalizable`
    /// (the caller logs it).
    pub fn cursor(
        rect: &ScreenRect,
        label: Option<String>,
        application_id: Option<String>,
        rotor: Option<String>,
        tree: &AccessibilityTreePayload,
        on_unnormalizable: impl FnOnce(&TrailError),
    ) -> ScreenReaderCursor {
        let node = Self::node(rect, &tree.nodes);
        let frame = Self::normalized_frame(rect, &tree.geometry.viewport_in_screen_points).unwrap_or_else(|error| {
            on_unnormalizable(&error);
            None
        });
        ScreenReaderCursor {
            element_id: node.map(|node| format!("e{}", node.index)),
            frame,
            label: label.or_else(|| node.and_then(|node| node.label.clone())),
            application_id: application_id.or_else(|| node.and_then(|node| node.application_id.clone())),
            rotor,
        }
    }
}
