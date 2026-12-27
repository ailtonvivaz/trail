use super::*;
use crate::drawing::read;
use roxmltree::Document;

const BAR: &str = r#"<path data-role="line" stroke="black" stroke-width="2" fill="none" d="M5 10L15 10"/>"#;

fn drawing(attributes: &str, layers: &str) -> Drawing {
    let svg = format!(r#"<svg viewBox="0 0 20 20" {attributes}><g id="regular">{layers}</g></svg>"#);
    read("sample", &svg).unwrap()
}

#[test]
fn all_nine_masters_have_their_own_stroke_and_margin() {
    let svg = symbol(&drawing("", BAR)).unwrap();
    let document = Document::parse(&svg).unwrap();
    let margins: Vec<_> = document
        .descendants()
        .filter_map(|node| {
            let master = node.attribute("id")?.strip_prefix("right-margin-")?;
            Some((master, node.attribute("x1")?))
        })
        .collect();
    assert_eq!(
        margins,
        [
            ("Ultralight-S", "1441.875"),
            ("Regular-S", "1447.302"),
            ("Black-S", "1455.946"),
            ("Ultralight-M", "1455.285"),
            ("Regular-M", "1461.67"),
            ("Black-M", "1471.84"),
            ("Ultralight-L", "1471.681"),
            ("Regular-L", "1479.036"),
            ("Black-L", "1490.752"),
        ]
    );
}

#[test]
fn a_fill_keeps_its_curves_and_runs_counterclockwise_in_the_template() {
    let icon = drawing("", r#"<path data-role="solid" d="M2 4L18 4C18 10 18 12 18 16L2 16Z"/>"#);
    let svg = symbol(&icon).unwrap();
    let document = Document::parse(&svg).unwrap();
    let regular = document.descendants().find(|n| n.attribute("id") == Some("Regular-M")).unwrap();
    let path = regular.first_element_child().unwrap();
    assert_eq!(
        path.attribute("d"),
        Some("M1392 1124.67L1482.4 1124.67C1482.4 1102.07 1482.4 1090.77 1482.4 1056.87L1392 1056.87Z")
    );
    assert_eq!(path.attribute("data-clipstroke-keyframes"), None);
}

#[test]
fn strokes_in_one_layer_keep_separate_drawing_guides() {
    let icon = drawing("", &format!("{BAR}{}", BAR.replace(" 10", " 15")));
    let svg = symbol(&icon).unwrap();
    let document = Document::parse(&svg).unwrap();
    let regular = document.descendants().find(|n| n.attribute("id") == Some("Regular-M")).unwrap();
    let paths: Vec<_> =
        regular.children().filter(|n| n.is_element()).map(|n| n.attribute("data-clipstroke-keyframes")).collect();
    assert_eq!(paths, [Some("0 0 0 0.9995 0.11019 0 1 0.61019 0.5 0 0 1.9995 1.11019 0 1 1.61019 1.5")]);
}

#[test]
fn a_symbol_that_scales_instead_of_drawing_has_no_keyframes() {
    let svg = symbol(&drawing(r#"data-draw="false""#, BAR)).unwrap();
    let document = Document::parse(&svg).unwrap();
    let paths = document.descendants().filter(|n| n.has_tag_name("path"));
    assert_eq!(paths.map(|n| n.attribute("data-clipstroke-keyframes")).collect::<Vec<_>>(), [None; 9]);
}

#[test]
fn a_screen_its_stroke_and_an_attached_solid_move_as_one() {
    let icon = drawing(
        r#"data-base="device""#,
        &format!(
            r#"
        <path data-role="screen" data-color="blue" data-level="3" d="M2 4L18 4L18 16L2 16Z"/>
        {BAR}
        <path data-role="solid" d="M8 6L12 6L12 8L8 8Z"/>
        <path data-role="solid" data-color="green" data-value="0.5" d="M8 12L12 12L12 14L8 14Z"/>
    "#
        ),
    );
    let parts = parts(&icon, Weight::SYMBOL).unwrap();
    let layers: Vec<_> = parts.iter().map(|p| (p.group, p.guides.len())).collect();
    assert_eq!(layers, [(0, 0), (0, 2), (0, 0), (1, 0)]);
    let css = styles(&icon, &parts);
    let screen = "-sfsymbols-clear-behind:true;-sfsymbols-motion-group:0;-sfsymbols-layer-tags:trail.device";
    assert_eq!(
        css.lines().take(3).collect::<Vec<_>>(),
        [
            format!(".monochrome-0 {{opacity:0.0;{screen}}}"),
            format!(".multicolor-0:systemBlueColor {{{screen}}}"),
            format!(".hierarchical-0:tertiary {{{screen}}}"),
        ]
    );
    assert_eq!(
        css.lines().last(),
        Some(
            ".hierarchical-3:primary {-sfsymbols-clear-behind:true;-sfsymbols-motion-group:1;-sfsymbols-layer-tags:trail.device;-sfsymbols-variable-threshold:0.5}"
        )
    );
}

#[test]
fn a_replacement_moves_only_its_own_parts() {
    let icon = drawing(
        r#"data-base="device""#,
        r#"
        <path data-role="solid" data-part="enclosure" data-shape="window" d="M2 4L18 4L18 16L2 16Z"/>
        <path data-role="solid" data-part="badge" d="M12 4L16 4L16 8L12 8Z"/>
        <path data-role="cut" data-part="slash" d="M1 3L3 1L19 17L17 19Z"/>
        <path data-role="solid" data-part="slash" d="M1 2L2 1L19 18L18 19Z"/>
    "#,
    );
    let parts = parts(&icon, Weight::SYMBOL).unwrap();
    let css = styles(&icon, &parts);
    let tags: Vec<_> = css
        .lines()
        .step_by(3)
        .map(|line| {
            let (start, tag) = line.split_once(";-sfsymbols-layer-tags:").unwrap();
            (start.contains("opacity:0.0"), tag.trim_end_matches('}'))
        })
        .collect();
    assert_eq!(
        tags,
        [
            (false, "_enclosure.stroke trail.sample trail.shape.window"),
            (false, "_badge trail.sample"),
            (true, "_slash trail.sample"),
            (false, "_slash trail.sample"),
        ]
    );
    assert_eq!(parts.iter().map(|p| p.group).collect::<Vec<_>>(), [0, 1, 2, 2]);
}

#[test]
fn a_cut_must_cover_the_whole_solid_over_it() {
    let icon = drawing(
        "",
        r#"
        <path data-role="cut" d="M3 4L18 4L18 16L3 16Z"/>
        <path data-role="solid" d="M2 4L18 4L18 16L2 16Z"/>
    "#,
    );
    assert_eq!(
        symbol(&icon),
        Err("at Ultralight, a part sticks out of the cut under it, which leaves a sliver of what is behind".into())
    );
}
