//! Bars of fixed chrome, the strict on-screen rule and the scroll's geometric correction. The
//! fixture mirrors a native sample's list tab as the iOS host tree reads it on a 402×874 pt phone:
//! a title bar group listed before the content it is drawn over, rows wrapped in nested groups,
//! sections with no children, and a tab bar container after the content.

use crate::support;

use std::collections::HashSet;

use support::rect;
use trail_base::{DeviceId, DeviceNamespace, TrailError};
use trail_runtime::*;

const VIEWPORT_WIDTH: f64 = 402.0;
const VIEWPORT_HEIGHT: f64 = 874.0;

/// Indices in the fixture (platform index = position).
const TITLE_BAR: usize = 2;
const CONTENT: usize = 5;
const ENTRY: usize = 9;
const TEXT_FILL: usize = 11;
const TAB_BAR: usize = 13;

type Frame = (f64, f64, f64, f64);

#[derive(Clone)]
struct Node {
    parent: Option<usize>,
    role: PerceptionRole,
    identifier: Option<&'static str>,
    label: Option<&'static str>,
    frame: Frame,
}

fn group(parent: Option<usize>, frame: Frame) -> Node {
    Node { parent, role: PerceptionRole::Other, identifier: None, label: None, frame }
}

fn element(
    parent: usize,
    role: PerceptionRole,
    identifier: Option<&'static str>,
    label: Option<&'static str>,
    frame: Frame,
) -> Node {
    Node { parent: Some(parent), role, identifier, label, frame }
}

/// The sample after the list scrolled: `multi-touch.entry` under the inline title bar.
fn fixture(entry: Frame, extra: Vec<Node>) -> Vec<Node> {
    use PerceptionRole as Role;
    let mut nodes = vec![
        Node { role: Role::Application, ..group(None, (0.0, 0.0, 402.0, 874.0)) },
        group(Some(0), (0.0, 0.0, 402.0, 874.0)),
        element(1, Role::Other, Some("Fixtures"), None, (0.0, 62.0, 402.0, 54.0)),
        element(2, Role::Text, None, Some("Fixtures"), (16.0, 73.7, 64.3, 20.7)),
        element(2, Role::Button, Some("sample.reset-all"), Some("Reset all"), (345.0, 66.0, 37.0, 36.0)),
        element(1, Role::Other, Some("fixtures.screen"), None, (0.0, 0.0, 402.0, 874.0)),
        // A section: wider than the screen, no children (its rows are its siblings).
        group(Some(5), (-16.0, -8.7, 434.0, 474.0)),
        group(Some(5), entry),
        group(Some(7), entry),
        element(8, Role::Button, Some("multi-touch.entry"), Some("Multi-touch"), entry),
        group(Some(5), (16.0, 300.0, 370.0, 52.0)),
        element(10, Role::Button, Some("text-fill.entry"), Some("Text fill"), (16.0, 300.0, 370.0, 52.0)),
        element(5, Role::Button, Some("far.entry"), Some("Far"), (16.0, 1200.0, 370.0, 52.0)),
        element(1, Role::Other, None, Some("Tab Bar"), (0.0, 791.0, 402.0, 83.0)),
        element(13, Role::Tab, Some("tab.journeys"), Some("Journeys"), (25.0, 795.0, 100.0, 54.0)),
        element(13, Role::Tab, Some("tab.fixtures"), Some("Fixtures"), (193.0, 795.0, 100.0, 54.0)),
    ];
    nodes.extend(extra);
    nodes
}

fn scrolled() -> Vec<Node> {
    fixture((16.0, 83.7, 370.0, 52.0), Vec::new())
}

fn snapshot(nodes: &[Node]) -> PerceptionSnapshot {
    let application_id = "com.example.app";
    let platform = nodes
        .iter()
        .enumerate()
        .map(|(index, node)| {
            let platform_role = match node.role {
                PerceptionRole::Button => "AXButton",
                PerceptionRole::Tab => "AXRadioButton",
                _ => "AXGroup",
            };
            let (x, y, width, height) = node.frame;
            let mut platform = PlatformPerceptionNode::new(
                index,
                node.parent,
                node.role,
                platform_role,
                rect(x, y, width, height),
                true,
            );
            platform.accessibility_identifier = node.identifier.map(str::to_owned);
            platform.label = node.label.map(str::to_owned);
            platform
        })
        .collect();
    let geometry =
        ScreenGeometry::new(rect(0.0, 0.0, VIEWPORT_WIDTH, VIEWPORT_HEIGHT), None, 3.0, None, None, None).unwrap();
    let observation = PlatformPerceptionObservation::new(application_id, geometry, platform);
    let request = PerceptionRequest::new(application_id).unwrap();
    let provenance = PerceptionProvenance {
        snapshot_id: "bars".to_owned(),
        device_id: DeviceId::new(DeviceNamespace::IosSimulator, "device").unwrap(),
        session_id: "session".to_owned(),
        generation: 1,
        mutation_sequence: 0,
        captured_at_monotonic_nanoseconds: 1,
    };
    PerceptionSnapshotBuilder::build(observation, &request, provenance).unwrap()
}

fn refusal(identifier: &str, snapshot: &PerceptionSnapshot) -> Option<TrailError> {
    let query = ElementQuery::new(ElementQueryFields {
        accessibility_identifier: Some(identifier.to_owned()),
        ..ElementQueryFields::default()
    })
    .unwrap();
    ElementQueryResolver::resolve(&query, snapshot).err()
}

fn detail(error: Option<&TrailError>, key: &str) -> Option<String> {
    error?.detail_value(key).map(str::to_owned)
}

fn viewport() -> ScreenRect {
    rect(0.0, 0.0, VIEWPORT_WIDTH, VIEWPORT_HEIGHT)
}

// Which elements are bars

#[test]
fn the_title_bar_and_the_tab_bar_container_are_bars_row_wrappers_and_sections_are_not() {
    let snapshot = snapshot(&scrolled());
    let items = ElementQueryResolver::coverage_items(&snapshot);
    assert!(items[TITLE_BAR].bar);
    assert!(items[TAB_BAR].bar);
    // Wrapped twice around the entry, inside content whose children run past the screen.
    assert!(!items[7].bar);
    assert!(!items[8].bar);
    // A section holds nothing of its own.
    assert!(!items[6].bar);
    // The content itself spans the screen: not a band.
    assert!(!items[CONTENT].bar);
}

#[test]
fn a_bar_covers_through_to_its_edge_the_status_bar_strip_above_the_title_bar_the_home_strip_under_the_tab_bar() {
    let top = CoverageRule::edge_frame(&rect(0.0, 62.0, 402.0, 54.0), &viewport());
    assert_eq!(top.y, 0.0);
    assert_eq!(top.height, 116.0);
    let bottom = CoverageRule::edge_frame(&rect(0.0, 791.0, 402.0, 60.0), &viewport());
    assert_eq!(bottom.y, 791.0);
    assert_eq!(bottom.height, 83.0);
}

// T1: a row scrolled under the title bar

#[test]
fn t1_a_row_under_the_title_bar_listed_before_it_is_covered_by_the_bar() {
    let snapshot = snapshot(&scrolled());
    let error = refusal("multi-touch.entry", &snapshot);
    assert_eq!(detail(error.as_ref(), "reason").as_deref(), Some(tap_refusal_reason::COVERED));
    assert_eq!(detail(error.as_ref(), "cause").as_deref(), Some("Fixtures"));
    assert_eq!(detail(error.as_ref(), "coveringElementId"), Some(format!("node-{TITLE_BAR}")));
    // The snapshot says the same.
    let entry = format!("node-{ENTRY}");
    let covers = ElementQueryResolver::covers(&snapshot, &HashSet::from([entry.as_str()]));
    assert_eq!(covers.get(&entry).map(String::as_str), Some("Fixtures"));
}

#[test]
fn a_row_under_the_status_bar_strip_above_the_title_bar_is_covered_by_the_bar() {
    let snapshot = snapshot(&fixture((16.0, 20.0, 370.0, 30.0), Vec::new()));
    let error = refusal("multi-touch.entry", &snapshot);
    assert_eq!(detail(error.as_ref(), "reason").as_deref(), Some(tap_refusal_reason::COVERED));
}

#[test]
fn the_bars_own_control_is_never_covered_by_the_row_scrolled_under_the_bar() {
    // The entry (later in the tree, acting) holds the Reset button's point: y 84 inside 83.7–135.7.
    let snapshot = snapshot(&scrolled());
    assert!(refusal("sample.reset-all", &snapshot).is_none());
    assert!(refusal("text-fill.entry", &snapshot).is_none());
}

#[test]
fn content_cut_right_below_the_title_bar_still_runs_on_past_it_a_row_reported_under_the_bar_is_covered() {
    let mut nodes = scrolled();
    nodes[CONTENT].frame = (0.0, 116.0, 402.0, 758.0);
    let snapshot = snapshot(&nodes);
    let error = refusal("multi-touch.entry", &snapshot);
    assert_eq!(detail(error.as_ref(), "cause").as_deref(), Some("Fixtures"));
}

#[test]
fn a_smaller_branch_beside_the_title_bar_a_toast_is_not_under_it() {
    let toast = vec![
        group(Some(1), (100.0, 70.0, 200.0, 30.0)),
        element(16, PerceptionRole::Button, Some("toast.action"), Some("Undo"), (100.0, 70.0, 200.0, 30.0)),
    ];
    let snapshot = snapshot(&fixture((16.0, 83.7, 370.0, 52.0), toast));
    assert!(refusal("toast.action", &snapshot).is_none());
}

// T2: a row past the bottom edge, under the tab bar

#[test]
fn t2_a_row_whose_centre_lies_2_pt_past_the_bottom_edge_is_off_screen_listed_and_refused_as_such() {
    let snapshot = snapshot(&fixture((16.0, 850.0, 370.0, 52.0), Vec::new()));
    let error = refusal("multi-touch.entry", &snapshot);
    assert_eq!(detail(error.as_ref(), "reason").as_deref(), Some(tap_refusal_reason::NOT_HITTABLE));
    assert_eq!(detail(error.as_ref(), "cause").as_deref(), Some("offscreen"));
    assert_eq!(detail(error.as_ref(), "y").as_deref(), Some("1.002"));
    assert_eq!(
        AgentPerceptionProjector::placement(&rect(16.0, 850.0, 370.0, 52.0), &viewport()),
        Placement::Offscreen(PerceptionOffscreenSide::Below)
    );
}

#[test]
fn a_row_whose_centre_lies_in_the_strip_under_the_floating_tab_bar_is_covered_by_the_tab_bar() {
    // Centre y 860: under the container (791–874), below the tabs' own row (795–849).
    let snapshot = snapshot(&fixture((16.0, 846.0, 370.0, 28.0), Vec::new()));
    let error = refusal("multi-touch.entry", &snapshot);
    assert_eq!(detail(error.as_ref(), "reason").as_deref(), Some(tap_refusal_reason::COVERED));
    assert_eq!(detail(error.as_ref(), "cause").as_deref(), Some("tab bar"));
}

#[test]
fn half_a_point_of_rounding_slack_no_more() {
    // Centre 874.4: rounding.
    assert_eq!(AgentPerceptionProjector::placement(&rect(0.0, 864.4, 402.0, 20.0), &viewport()), Placement::OnScreen);
    // Centre 875: past the edge.
    assert_eq!(
        AgentPerceptionProjector::placement(&rect(0.0, 865.0, 402.0, 20.0), &viewport()),
        Placement::Offscreen(PerceptionOffscreenSide::Below)
    );
    assert_eq!(
        AgentPerceptionProjector::point_placement(ScreenPoint::new(10.0, -1.0).unwrap(), &viewport()),
        Placement::Offscreen(PerceptionOffscreenSide::Above)
    );
}

// Scroll correction

#[test]
fn the_clear_band_runs_from_the_title_bars_bottom_to_the_tab_bars_top() {
    let snapshot = snapshot(&scrolled());
    let elements = &snapshot.elements;
    let band = ScrollEngine::clear_band(&snapshot, &elements[CONTENT], &elements[ENTRY]).unwrap();
    assert_eq!(band.min_y, 116.0);
    assert_eq!(band.max_y, 791.0);
    assert!(!band.holds(&elements[ENTRY].frame_in_screen_points, ScrollAxis::Vertical));
    assert!(band.holds(&elements[TEXT_FILL].frame_in_screen_points, ScrollAxis::Vertical));
}

#[test]
fn correction_a_slow_swipe_inside_the_band_that_moves_the_targets_centre_to_the_bands_centre() {
    let band = ScrollClearBand { min_x: 0.0, min_y: 116.0, max_x: 402.0, max_y: 791.0 };
    // Under the title bar: centre 109.7, band centre 453.5 → the finger travels 343.8 down.
    let down =
        ScrollEngine::correction(&rect(16.0, 83.7, 370.0, 52.0), &band, ScrollAxis::Vertical, &viewport()).unwrap();
    assert!(((down.to.y - down.from.y) * 874.0 - 343.8).abs() < 0.01);
    assert!(down.from.y * 874.0 >= 116.0 && down.to.y * 874.0 <= 791.0);
    assert_eq!(down.duration.milliseconds, ScrollEngine::CORRECTION_MILLISECONDS);
    // Far below: the travel is capped to 80% of the band, still inside it.
    let capped =
        ScrollEngine::correction(&rect(16.0, 2000.0, 370.0, 52.0), &band, ScrollAxis::Vertical, &viewport()).unwrap();
    assert!(((capped.from.y - capped.to.y) * 874.0 - 0.8 * 675.0).abs() < 0.01);
    assert!(capped.to.y * 874.0 >= 116.0 && capped.from.y * 874.0 <= 791.0);
    // Already at the centre: nothing to correct.
    assert_eq!(
        ScrollEngine::correction(&rect(16.0, 427.5, 370.0, 52.0), &band, ScrollAxis::Vertical, &viewport()),
        None
    );
}
