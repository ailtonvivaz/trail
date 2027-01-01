//! Matching the reader's cursor to the tree by geometry.

use crate::support;

use support::*;
use trail_base::TrailErrorCode;
use trail_runtime::NormalizedPoint;
use trail_tools::*;

fn at(index: usize, x: f64, y: f64, width: f64, height: f64) -> AccessibilityNode {
    node(AccessibilityNodeInit {
        index,
        depth: 1,
        label: text("same label"),
        frame_in_screen_points: Some(rect(x, y, width, height)),
        ..Default::default()
    })
}

#[test]
fn the_cursor_finds_its_element_by_frame_never_by_text() {
    let row = at(1, 16.0, 300.0, 370.0, 44.0);
    let nodes = [at(0, 0.0, 0.0, 402.0, 874.0), row.clone()];
    let found = |x, y, width, height| ScreenReaderCursorMatch::node(&rect(x, y, width, height), &nodes);
    assert_eq!(found(16.0, 300.0, 370.0, 44.0), Some(&row));
    // VoiceOver pads some frames a few points.
    assert_eq!(found(12.0, 297.0, 378.0, 50.0), Some(&row));
    // Nothing overlaps enough: no id rather than a guess.
    assert_eq!(found(100.0, 600.0, 50.0, 20.0), None);
}

#[test]
fn the_frame_is_a_clamped_fraction_of_the_viewport() {
    let viewport = rect(0.0, 0.0, 400.0, 800.0);
    let frame =
        |x, y, width, height| ScreenReaderCursorMatch::normalized_frame(&rect(x, y, width, height), &viewport).unwrap();
    assert_eq!(frame(100.0, 200.0, 200.0, 400.0), Some(NormalizedRect::new(0.25, 0.25, 0.5, 0.5).unwrap()));
    assert_eq!(frame(300.0, 700.0, 400.0, 400.0), Some(NormalizedRect::new(0.75, 0.875, 0.25, 0.125).unwrap()));
    let empty =
        ScreenReaderCursorMatch::normalized_frame(&rect(0.0, 0.0, 1.0, 1.0), &rect(0.0, 0.0, 0.0, 0.0)).unwrap();
    assert_eq!(empty, None);
}

#[test]
fn a_cursor_move_to_an_element_aims_at_its_centre() {
    let tree = AccessibilityTreePayload::new(
        geometry(400.0, 800.0, 3.0),
        vec![at(0, 0.0, 0.0, 400.0, 800.0), at(1, 100.0, 200.0, 200.0, 400.0)],
        None,
        None,
        None,
    )
    .unwrap();
    assert_eq!(
        ScreenReaderCursorMatch::activation_point("e1", &tree).unwrap(),
        NormalizedPoint::new(0.5, 0.5).unwrap()
    );
    let error = ScreenReaderCursorMatch::activation_point("e9", &tree).unwrap_err();
    assert_eq!(error.code, TrailErrorCode::TargetNotFound);
}

#[test]
fn cursor_prefers_the_projected_tree_id_over_a_similar_identifier() {
    let nodes = [(0, None), (1, Some("e2")), (2, Some("checkout"))];
    assert_eq!(ScreenReaderCursorMatch::element_position("e2", nodes).unwrap(), 2);
    assert_eq!(ScreenReaderCursorMatch::element_position("checkout", nodes).unwrap(), 2);
    assert_eq!(
        ScreenReaderCursorMatch::element_position("missing", nodes).unwrap_err().code,
        TrailErrorCode::TargetNotFound
    );
}
