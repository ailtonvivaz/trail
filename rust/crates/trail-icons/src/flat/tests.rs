use super::*;
use crate::drawing::read;
use kurbo::Shape;
use roxmltree::Document;

fn drawing(attributes: &str, layers: &str) -> Drawing {
    read("test-phone", &format!(r#"<svg viewBox="0 0 20 20" {attributes}><g id="regular">{layers}</g></svg>"#)).unwrap()
}

#[test]
fn a_cut_must_cover_the_front_down_to_a_twentieth_of_a_unit() {
    let front = drawing("", r#"<path data-role="solid" d="M0 0L10 0L10 10L0 10Z"/>"#);
    for (offset, expected) in [("0", false), ("0.049", false), ("0.05", true), ("0.051", true)] {
        let cut = drawing("", &format!(r#"<path data-role="cut" d="M{offset} 0L10 0L10 10L{offset} 10Z"/>"#));
        assert_eq!(sticks_out(&front.regular[0].path, &cut.regular[0].path), expected, "offset {offset}");
    }
}

#[test]
fn paint_leaves_a_tenth_of_a_unit_of_overlap_and_a_cut_leaves_none() {
    for (role, expected) in [("solid", vec!["76.96", "25"]), ("cut", vec!["75"])] {
        let icon = drawing(
            "",
            &format!(
                r#"<path data-role="screen" data-color="blue" d="M1 1L11 1L11 11L1 11Z"/>
               <path data-role="{role}" d="M4 4L9 4L9 9L4 9Z"/>"#
            ),
        );
        let parts = flattened(&icon, Weight::REGULAR).unwrap();
        let areas: Vec<_> = parts.iter().map(|part| number(path(&part.area).area().abs(), 2)).collect();
        assert_eq!(areas, expected);
    }
}

#[test]
fn a_screen_extends_under_both_edges_of_a_ring_but_stays_visible_in_its_center() {
    let icon = drawing(
        "",
        r#"<path data-role="screen" data-color="blue" d="M0 0L10 0L10 10L0 10Z"/>
           <path data-role="solid" fill-rule="evenodd" d="M2 2L8 2L8 8L2 8ZM4 4L6 4L6 6L4 6Z"/>"#,
    );
    let parts = flattened(&icon, Weight::REGULAR).unwrap();
    let screen = path(&parts[0].area);
    assert_eq!([2.05, 2.15, 3.85, 3.95, 5.].map(|x| screen.contains(P::new(x, 5.))), [true, false, false, true, true]);
}

#[test]
fn a_cut_only_removes_earlier_paint_and_another_fill_can_cover_the_hole() {
    let icon = drawing(
        "",
        r#"
        <path data-role="solid" d="M0 0L10 0L10 10L0 10Z"/>
        <path data-role="cut" d="M2 2L8 2L8 8L2 8Z"/>
        <path data-role="solid" d="M3 3L7 3L7 7L3 7Z"/>"#,
    );
    let parts = flattened(&icon, Weight::REGULAR).unwrap();
    assert_eq!(parts.len(), 1);
    let shape = path(&parts[0].area);
    assert_eq!([1., 2.5, 5., 11.].map(|x| shape.contains(P::new(x, 5.))), [true, false, true, false]);
}

#[test]
fn an_icon_removed_entirely_by_a_cut_is_an_error() {
    let icon = drawing(
        "",
        r#"
        <path data-role="solid" d="M1 1L2 1L2 2L1 2Z"/>
        <path data-role="cut" d="M0 0L3 0L3 3L0 3Z"/>"#,
    );
    assert_eq!(web(&icon), Err("no visible part remains after the cuts".into()));
}

#[test]
fn android_centers_a_larger_drawing_in_a_larger_viewport() {
    let icon = drawing(r#"data-size="1.2""#, r#"<path data-role="solid" d="M5 5L15 5L15 15L5 15Z"/>"#);
    let files = android(&icon).unwrap();
    assert_eq!(files.len(), 1);
    let (name, xml) = &files[0];
    assert_eq!(name, "trail_test_phone.xml");
    let doc = Document::parse(xml).unwrap();
    let root = doc.root_element();
    let ns = "http://schemas.android.com/apk/res/android";
    assert_eq!(
        ["width", "height", "viewportWidth", "viewportHeight"].map(|key| root.attribute((ns, key)).unwrap()),
        ["28.8dp", "28.8dp", "24", "24"]
    );
    let data = root.first_element_child().unwrap().attribute((ns, "pathData")).unwrap();
    assert_eq!(BezPath::from_svg(data).unwrap().bounding_box(), Rect::new(6., 6., 18., 18.));
}

fn phone() -> Drawing {
    drawing(
        r#"data-disc="true""#,
        r#"
        <path data-role="screen" data-color="blue" d="M3 3L17 3L17 17L3 17Z"/>
        <path data-role="line" data-level="2" fill="none" stroke="black" stroke-width="2" d="M8 10L12 10"/>"#,
    )
}

#[test]
fn android_separates_the_thin_outline_from_the_screen_on_a_disc() {
    let files = android(&phone()).unwrap();
    let names: Vec<_> = files.iter().map(|(name, _)| name.as_str()).collect();
    assert_eq!(names, ["trail_test_phone.xml", "trail_test_phone_outline.xml", "trail_test_phone_screen.xml"]);
    let mut heights = Vec::new();
    for (_, xml) in files {
        let doc = Document::parse(&xml).unwrap();
        let element = doc.root_element().first_element_child().unwrap();
        let data = element.attribute(("http://schemas.android.com/apk/res/android", "pathData")).unwrap();
        let path = BezPath::from_svg(data).unwrap();
        heights.push(number(path.bounding_box().height(), 1));
    }
    assert_eq!(heights, ["2", "0.9", "14"]);
}

#[test]
fn an_android_disc_needs_its_own_screen() {
    let icon = drawing(r#"data-disc="true""#, r#"<path data-role="solid" d="M1 1L3 1L3 3L1 3Z"/>"#);
    assert_eq!(android(&icon), Err("no visible screen for the Android drawable".into()));
}

#[test]
fn web_keeps_the_screen_below_the_stroke_in_both_weights() {
    let svg = format!("<svg>{}</svg>", web(&phone()).unwrap());
    let doc = Document::parse(&svg).unwrap();
    let symbols: Vec<_> = doc.root_element().children().filter(|n| n.is_element()).collect();
    assert_eq!(
        symbols.iter().map(|s| s.attribute("id").unwrap()).collect::<Vec<_>>(),
        ["test-phone", "test-phone-disc"]
    );
    for symbol in symbols {
        let paints: Vec<_> =
            symbol.children().map(|n| (n.attribute("fill").unwrap(), n.attribute("fill-opacity"))).collect();
        assert_eq!(
            paints,
            [
                ("var(--trail-icon-screen, currentColor)", Some("var(--trail-icon-screen-opacity, .28)")),
                ("var(--trail-icon-2, currentColor)", None),
            ]
        );
    }
}

#[test]
fn commands_keep_absolute_curves_and_round_tiny_values_to_zero() {
    let path = BezPath::from_svg("M-0.004 2L3 4Q5 6 7 8C9 10 11 12 13 14Z").unwrap();
    assert_eq!(commands(&path, 2), "M0 2L3 4Q5 6 7 8C9 10 11 12 13 14Z");
}

#[test]
fn clipping_noise_at_a_half_step_does_not_move_a_straight_edge() {
    let line = BezPath::from_svg("M7.17499996 13.3250001L12.8250001 7.2750001L9.2250001 10.7749999Z").unwrap();
    assert_eq!(clipped_commands(&line), "M7.18 13.32L12.82 7.28L9.22 10.78Z");
    assert_eq!(commands(&line, 2), "M7.17 13.33L12.83 7.28L9.23 10.77Z");
}

#[test]
fn a_round_corner_is_one_curve_instead_of_a_line_for_every_sample() {
    let corner: Vec<_> = (0..=32)
        .map(|i| {
            let angle = std::f64::consts::FRAC_PI_2 * i as f64 / 32.;
            P::new(angle.cos(), angle.sin())
        })
        .collect();
    let curve = fit(&corner).unwrap();
    assert_eq!([curve.p0, curve.p3], [corner[0], corner[32]]);
    for i in 0..=100 {
        let point = curve.eval(i as f64 / 100.);
        assert!((point.distance(P::ZERO) - 1.).abs() < 0.005);
    }
}

#[test]
fn a_curve_that_hits_the_vertices_but_overshoots_between_them_is_rejected() {
    let corners = [P::ZERO, P::new(0., 0.25), P::new(0.25, 0.25), P::new(0.25, 0.5)];
    assert_eq!(fit(&corners), None);
    assert_eq!(fit(&[P::ZERO; 4]), None);
}
