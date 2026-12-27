use super::*;
use Segment::{Curve, Line};

fn square(lo: f64, hi: f64) -> Subpath {
    let [a, b, c, d] = [P::new(lo, lo), P::new(hi, lo), P::new(hi, hi), P::new(lo, hi)];
    Subpath { segments: vec![Line(a, b), Line(b, c), Line(c, d)], closed: true }
}

fn arch(size: f64) -> Subpath {
    Subpath { segments: vec![Curve(P::ZERO, P::new(0.0, size), P::new(size, size), P::new(size, 0.0))], closed: false }
}

#[test]
fn the_curve_bounds_and_area_exclude_the_space_above_the_arch() {
    let curve = arch(10.0);
    assert_eq!(curve.area(), -60.0);
    assert_eq!(bounds(&[curve]), Rect::new(0.0, 0.0, 10.0, 7.5));
}

#[test]
fn nested_even_odd_rings_become_a_hole_and_an_island() {
    for closed in [true, false] {
        let outer = Subpath { closed, ..square(0.0, 10.0) };
        let path = vec![outer.clone(), square(1.0, 9.0), square(2.0, 8.0)];
        assert_eq!(nonzero(path), [outer, square(1.0, 9.0).reversed(), square(2.0, 8.0)]);
    }
}

#[test]
fn reorienting_a_whole_region_keeps_its_hole() {
    assert_eq!(
        oriented(vec![square(0.0, 10.0).reversed(), square(1.0, 9.0)]),
        [square(0.0, 10.0), square(1.0, 9.0).reversed()]
    );
}

#[test]
fn dots_grow_in_place_but_whole_icons_grow_about_the_grid_center() {
    let dot = [square(2.0, 4.0)];
    assert_eq!(scaled(&dot, 2.0, None), [square(1.0, 5.0)]);
    assert_eq!(scaled(&dot, 2.0, Some(P::new(10.0, 10.0))), [square(-6.0, -2.0)]);
}

#[test]
fn a_master_can_move_past_the_control_points_of_a_lighter_weight() {
    assert_eq!(mix(&[arch(10.0)], &[arch(8.0)], 1.5), Ok(vec![arch(7.0)]));
}

#[test]
fn a_master_needs_the_same_contours_commands_and_closures() {
    let straight = Subpath { segments: vec![Line(P::ZERO, P::new(10.0, 0.0))], closed: false };
    for other in [vec![], vec![straight], vec![Subpath { closed: true, ..arch(10.0) }]] {
        assert_eq!(mix(&[arch(10.0)], &other, 1.0), Err("its weights have different points".to_owned()));
    }
}

fn keyframes(guides: &[Guide]) -> Vec<(u8, f64, f64, f64)> {
    let rounded = |x: f64| (x * 100_000.0).round() / 100_000.0;
    guides.iter().map(|g| (g.kind, rounded(g.progress), rounded(g.left), rounded(g.right))).collect()
}

#[test]
fn a_round_line_uses_opposite_sides_of_one_outline() {
    let line = Subpath { segments: vec![Line(P::ZERO, P::new(8.0, 0.0))], closed: false };
    let (outline, guides) = stroke(&[line], 2.0);
    assert_eq!(bounds(&outline), Rect::new(-1.0, -1.0, 9.0, 1.0));
    assert_eq!(keyframes(&guides), [(0, 0.0, 0.0005, 0.85904), (0, 1.0, 0.35904, 0.5)]);
}

#[test]
fn a_closed_stroke_wraps_both_outlines_at_the_seam() {
    let (outline, guides) = stroke(&[square(0.0, 8.0)], 2.0);
    assert_eq!(outline.len(), 2);
    assert_eq!(
        keyframes(&guides),
        [
            (4, 0.0, 0.5, 1.5),
            (0, 0.25, 0.72949, 1.225),
            (0, 0.5, 0.97949, 1.975),
            (0, 0.75, 0.22949, 1.725),
            (0, 1.0, 0.5, 1.5),
        ]
    );
}

#[test]
fn a_tiny_or_concave_ring_keeps_the_stroke_open() {
    let mut concave = square(0.0, 8.0);
    concave.segments.push(Line(P::new(0.0, 8.0), P::new(4.0, 4.0)));
    for (ring, outlines, kind) in [(concave, 1, 0), (square(0.0, 6.0), 1, 0), (square(0.0, 6.001), 2, 4)] {
        let (outline, guides) = stroke(&[ring], 1.0);
        assert_eq!((outline.len(), guides[0].kind), (outlines, kind));
    }
}

#[test]
fn inflections_split_at_the_same_point_for_every_width() {
    let s = Subpath {
        segments: vec![Curve(P::ZERO, P::new(2.0, 4.0), P::new(6.0, -4.0), P::new(8.0, 0.0))],
        closed: false,
    };
    for width in [-0.25, 0.5, 3.0] {
        let (outline, guides) = stroke(std::slice::from_ref(&s), width);
        assert_eq!(outline[0].segments.len(), 8);
        assert_eq!(keyframes(&guides).iter().map(|f| f.1).collect::<Vec<_>>(), [0.0, 0.25, 0.5, 0.75, 1.0]);
    }
}

#[test]
fn degenerate_segments_leave_no_geometry_or_guides() {
    let point = Subpath { segments: vec![Line(P::ZERO, P::ZERO)], closed: true };
    assert_eq!(stroke(&[point], 1.0), (vec![], vec![]));
}

#[test]
fn flipping_guides_preserves_outline_indices_and_progress() {
    let guide = Guide { kind: 4, progress: 0.25, left: 2.125, right: 3.75 };
    assert_eq!(guide.flipped(), Guide { kind: 4, progress: 0.25, left: 2.875, right: 3.25 });
}
