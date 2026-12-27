use super::*;
use crate::geometry::{P, Segment, Subpath};
use kurbo::Rect;

fn drawing(paths: &str) -> Result<Drawing> {
    read("test", &format!(r#"<svg viewBox="0 0 20 20"><g id="regular">{paths}</g></svg>"#))
}

#[test]
fn growth_preserves_the_stroke_and_scales_every_control_point_around_the_grid_center() {
    let svg = r#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 20 20" data-size="1.5" data-draw="false" data-disc="true" data-base="sound">
        <g id="regular">
            <path data-role="line" data-level="2" data-color="blue" data-part="enclosure" data-shape="circle"
                data-value="0.0" fill="none" stroke="blue" stroke-width="1.55" d="M8,8C8 6 12 6 12 8ZM6 12L14 12"/>
        </g>
    </svg>"#;
    let icon = read("sound-off", svg).unwrap();
    let layer = &icon.regular[0];
    assert_eq!(
        (icon.name.as_str(), icon.base.as_deref(), icon.disc, icon.draws),
        ("sound-off", Some("sound"), true, false)
    );
    assert_eq!(
        (layer.role, layer.level, layer.color.as_str(), layer.width, layer.filled),
        (Role::Line, 2, "blue", 1.55, false)
    );
    assert_eq!(
        (layer.part.as_deref(), layer.shape.as_deref(), layer.value.as_deref()),
        (Some("enclosure"), Some("circle"), Some("0.0"))
    );
    assert_eq!(
        layer.path,
        [
            Subpath {
                segments: vec![Segment::Curve(P::new(7., 7.), P::new(7., 4.), P::new(13., 4.), P::new(13., 7.))],
                closed: true
            },
            Subpath { segments: vec![Segment::Line(P::new(4., 13.), P::new(16., 13.))], closed: false },
        ]
    );
}

#[test]
fn the_multicolor_screen_can_share_its_outline_color_but_not_an_interior_detail() {
    let screen = r#"<path data-role="screen" data-color="blue" d="M1 1L9 1L9 9L1 9Z"/>"#;
    let line = |d: &str| {
        drawing(&format!(r#"{screen}<path data-role="line" fill="none" stroke="blue" data-color="blue" d="{d}"/>"#))
    };
    assert_eq!(line("M1 1L9 1L9 9L1 9Z").unwrap().regular.len(), 2);
    assert_eq!(line("M1 2L10 2").unwrap().regular.len(), 2);
    assert_eq!(line("M1 2L9 2").err().as_deref(), Some("a part inside a blue screen needs a different data-color"));
}

#[test]
fn invalid_path_data_reports_which_part_of_the_format_it_breaks() {
    let commands = "use only explicit absolute M, L, C and Z commands";
    let range = "path coordinates are out of range for the 20 × 20 grid";
    for (d, error) in [
        ("", "a path must start with M"),
        ("L0 0", "a path must start with M"),
        ("M0 0Z", "a subpath must have at least one segment"),
        ("M0 0L1 2M1 1", "a subpath must have at least one segment"),
        ("M0 0l1 1", commands),
        ("M0 0Q1 1 2 2", commands),
        ("M0 0 1 1", commands),
        ("M0 0L1e999 1", range),
        ("M0 0C1 2 2000 4 3 4", range),
    ] {
        let result = drawing(&format!(r#"<path data-role="solid" d="{d}"/>"#));
        assert_eq!(result.err().as_deref(), Some(error), "{d}");
    }
}

#[test]
fn invalid_weights_and_symbol_tags_fail_before_rendering() {
    for (attr, expected) in [
        (r#"data-level="4""#, "data-level must be 1, 2 or 3"),
        (r#"data-color="yellow""#, "unknown data-color yellow"),
        (r#"data-part="other""#, "data-part must be slash, badge or enclosure"),
        (r#"data-shape="a&amp;b""#, "use lowercase letters, numbers and hyphens in data-shape"),
        (r#"data-value="NaN""#, "data-value must be a number from 0 to 1"),
        (r#"data-value="1.1""#, "data-value must be a number from 0 to 1"),
        (r#"stroke="red" stroke-width="0""#, "stroke-width must be positive and at most 20"),
    ] {
        let result = drawing(&format!(r#"<path data-role="solid" {attr} d="M0 0L1 1L0 1Z"/>"#));
        assert_eq!(result.err().as_deref(), Some(expected), "{attr}");
    }
}

#[test]
fn a_drawing_needs_the_grid_and_one_nonempty_regular_group() {
    let layer = r#"<path data-role="solid" d="M1 1L2 1L2 2Z"/>"#;
    for (grid, groups, error) in [
        ("0 0 24 24", String::new(), "the SVG grid must be 0 0 20 20"),
        ("0 0 20 20", format!(r#"<g id="thin">{layer}</g>"#), "no regular group"),
        ("0 0 20 20", r#"<g id="regular"/>"#.into(), "each weight needs at least one path"),
        ("0 0 20 20", format!(r#"<g id="regular">{layer}</g>"#).repeat(2), "each weight must have a single group"),
    ] {
        let result = read("test", &format!(r#"<svg viewBox="{grid}">{groups}</svg>"#));
        assert_eq!(result.err().as_deref(), Some(error));
    }
}

#[test]
fn a_heavier_stroke_grows_differently_for_a_line_a_rounded_fill_and_a_cut() {
    let icon = drawing(
        r#"
        <path data-role="line" d="M4 10L14 10" fill="none" stroke="blue" stroke-width="2"/>
        <path data-role="solid" d="M4 10L14 10L14 12L4 12Z" stroke="blue" stroke-width="2"/>
        <path data-role="cut" d="M4 10L14 10" fill="none" stroke="white" stroke-width="2"/>
    "#,
    )
    .unwrap();
    let parts = regions(&icon, Weight::BLACK).unwrap();
    let sizes: Vec<_> =
        parts.iter().map(|r| ((bounds(&r.area).height() * 100.).round() as u32, r.guides.len())).collect();
    assert_eq!(sizes, [(360, 2), (500, 0), (315, 2)]);
}

#[test]
fn only_small_solid_fills_grow_in_black() {
    let icon = drawing(
        r#"
        <path data-role="solid" d="M0 0L3.5 0L3.5 2L0 2Z"/>
        <path data-role="solid" d="M0 0L3.51 0L3.51 2L0 2Z"/>
        <path data-role="screen" d="M0 0L3.5 0L3.5 2L0 2Z"/>
    "#,
    )
    .unwrap();
    let areas: Vec<_> = regions(&icon, Weight::BLACK).unwrap().iter().map(|r| bounds(&r.area)).collect();
    assert_eq!(
        areas,
        [Rect::new(-0.4375, -0.25, 3.9375, 2.25), Rect::new(0., 0., 3.51, 2.), Rect::new(0., 0., 3.5, 2.)]
    );
}

#[test]
fn a_thin_drawing_moves_points_past_the_thin_group_for_the_device_disc() {
    let icon = read(
        "fold",
        r#"<svg viewBox="0 0 20 20">
        <g id="regular"><path data-role="solid" d="M1 1L6 1L6 6L1 6Z"/></g>
        <g id="thin"><path data-role="solid" d="M1 1L11 1L11 6L1 6Z"/></g>
    </svg>"#,
    )
    .unwrap();
    for (weight, right) in
        [(Weight::REGULAR, 6.), (Weight::SYMBOL, 7.5), (Weight::THIN, 13.), (Weight::ULTRALIGHT, 14.5)]
    {
        let area = &regions(&icon, weight).unwrap()[0].area;
        assert_eq!(bounds(area), Rect::new(1., 1., right, 6.));
    }
}

#[test]
fn strokes_with_no_length_are_reported_instead_of_making_empty_guides() {
    let icon = drawing(r#"<path data-role="line" d="M2 2L2 2" stroke="blue" fill="none"/>"#).unwrap();
    assert_eq!(regions(&icon, Weight::REGULAR).err().as_deref(), Some("a stroke needs a nonzero segment"));
}
