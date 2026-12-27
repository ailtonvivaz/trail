use std::collections::HashSet;

use trail_base::TrailResult;
use trail_ios_shared::IosAutomationElementType as Type;
use trail_runtime::{
    DevicePhysicalOrientation, PerceptionRole, PlatformPerceptionObservation, ScreenGeometry, ScreenPixelSize,
    ScreenPoint, ScreenRect, perception_limits,
};

use crate::*;

fn geometry() -> ScreenGeometry {
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, 402.0, 874.0).unwrap(),
        Some(ScreenPixelSize::new(1206, 2622).unwrap()),
        3.0,
        None,
        None,
        None,
    )
    .unwrap()
}

fn node(id: u64, parent: Option<usize>, element_type: Type) -> IosDeviceAxNode {
    IosDeviceAxNode {
        object: AxpTranslationObject { pid: 10, object_id: id, is_application_element: false },
        parent_index: parent,
        depth: 0,
        label: String::new(),
        value: String::new(),
        placeholder: String::new(),
        value_description: String::new(),
        identifier: String::new(),
        frame: Some(IosDeviceAxFrame::new(0.0, 0.0, 10.0, 10.0)),
        activation_point: None,
        automation_type: element_type.raw_value(),
        role: 0,
        traits: 0,
        is_element: Some(true),
        is_enabled: true,
        is_selected: false,
        is_focused: false,
        is_visible: true,
        is_remote: false,
        remote_pid: 0,
        child_count: 0,
        help: String::new(),
    }
}

fn labelled(id: u64, parent: usize, element_type: Type, label: &str) -> IosDeviceAxNode {
    IosDeviceAxNode { label: label.into(), ..node(id, Some(parent), element_type) }
}

fn traited(id: u64, parent: usize, element_type: Type, label: &str, traits: u64) -> IosDeviceAxNode {
    IosDeviceAxNode { traits, ..labelled(id, parent, element_type, label) }
}

fn observe_with(
    nodes: Vec<IosDeviceAxNode>,
    truncation: Option<IosDeviceAxTruncation>,
    owner: Option<&str>,
) -> TrailResult<PlatformPerceptionObservation> {
    let requests = nodes.len();
    IosDeviceAccessibilityPerceptionMapper::observation(
        &IosDeviceAxWalk { nodes, truncation, requests, foreign_processes: HashSet::new() },
        "com.example.app",
        geometry(),
        owner,
    )
}

fn observe(nodes: Vec<IosDeviceAxNode>) -> PlatformPerceptionObservation {
    observe_with(nodes, None, None).unwrap()
}

#[test]
fn roles_come_from_the_automation_type_with_the_shared_trait_overrides() {
    let observation = observe(vec![
        node(1, None, Type::Application),
        IosDeviceAxNode { identifier: "pay".into(), ..labelled(2, 0, Type::Button, "Pay") },
        traited(3, 0, Type::Button, "Terms", 1 << 1),
        IosDeviceAxNode {
            is_focused: true,
            placeholder: "Your name".into(),
            ..labelled(4, 0, Type::TextField, "Name")
        },
        labelled(5, 0, Type::StaticText, "Hello"),
        traited(6, 0, Type::Other, "", 1 << 9),
    ]);
    use PerceptionRole as Role;
    assert_eq!(
        observation.nodes.iter().map(|node| node.role).collect::<Vec<_>>(),
        [Role::Application, Role::Button, Role::Link, Role::TextField, Role::Text, Role::ProgressIndicator]
    );
    assert_eq!(observation.nodes[1].accessibility_identifier.as_deref(), Some("pay"));
    assert_eq!(observation.nodes[3].focused, Some(true));
    assert_eq!(observation.nodes[1].focused, None);
    assert_eq!(observation.nodes[3].placeholder.as_deref(), Some("Your name"));
    assert_eq!(observation.nodes[1].parent_index, Some(0));
}

#[test]
fn an_element_is_touched_where_it_says_unless_that_is_somewhere_else() {
    let row = |id, activation_point| IosDeviceAxNode {
        frame: Some(IosDeviceAxFrame::new(16.0, 480.0, 360.0, 50.0)),
        activation_point,
        ..labelled(id, 0, Type::Switch, "Subscribe")
    };
    let observation = observe(vec![
        node(1, None, Type::Application),
        row(2, Some((328.0, 506.0))),
        // What a field answers while it is edited.
        row(3, Some((0.0, 0.0))),
        row(4, None),
    ]);
    let point = |x, y| Some(ScreenPoint::new(x, y).unwrap());
    assert_eq!(
        observation.nodes.iter().map(|node| node.activation_point_in_screen_points).collect::<Vec<_>>(),
        [None, point(328.0, 506.0), point(196.0, 505.0), None]
    );
}

#[test]
fn a_flat_list_with_the_scrollable_trait_makes_the_parent_the_scrolling_area() {
    let scrollable = 1 << 33;
    let observation = observe(vec![
        node(1, None, Type::Application),
        labelled(2, 0, Type::Other, "Ajustes"),
        traited(3, 1, Type::Button, "Wi-Fi", scrollable),
        traited(4, 1, Type::Button, "Bluetooth", scrollable),
        labelled(5, 0, Type::Button, "Tab"),
    ]);
    assert_eq!(
        observation.nodes.iter().map(|node| node.scrollable).collect::<Vec<_>>(),
        [None, Some(true), None, None, None]
    );
}

#[test]
fn a_secure_field_never_leaks_its_value() {
    let observation = observe(vec![
        node(1, None, Type::Application),
        IosDeviceAxNode { value: "hunter2".into(), ..labelled(2, 0, Type::SecureTextField, "Password") },
        IosDeviceAxNode { value: "1234".into(), ..traited(3, 0, Type::TextField, "Pin", 1 << 24) },
    ]);
    assert_eq!(observation.nodes[1].value, None);
    assert_eq!(observation.nodes[2].value, None);
    assert_eq!(observation.nodes[2].role, PerceptionRole::SecureTextField);
}

#[test]
fn keys_mark_the_keyboard_visible_scroll_containers_are_scrollable_and_headers_are_headings() {
    let plain = observe(vec![node(1, None, Type::Application), node(2, Some(0), Type::Button)]);
    assert_eq!(plain.keyboard_visible, Some(false));
    let with_keys = observe(vec![
        node(1, None, Type::Application),
        node(2, Some(0), Type::Keyboard),
        labelled(3, 1, Type::Key, "a"),
    ]);
    assert_eq!(with_keys.keyboard_visible, Some(true));
    let scroll = observe(vec![
        node(1, None, Type::Application),
        node(2, Some(0), Type::Table),
        traited(3, 0, Type::StaticText, "Title", 1 << 16),
    ]);
    assert_eq!(scroll.nodes[1].scrollable, Some(true));
    assert_eq!(scroll.nodes[2].heading, Some(true));
    assert_eq!(scroll.nodes[0].scrollable, None);
}

#[test]
fn a_system_owner_turns_the_root_into_a_window_that_spans_the_screen() {
    let observation = observe_with(
        vec![
            IosDeviceAxNode { frame: None, ..node(1, None, Type::Application) },
            labelled(2, 0, Type::Button, "Allow"),
        ],
        None,
        Some("com.apple.springboard"),
    )
    .unwrap();
    assert_eq!(observation.nodes[0].role, PerceptionRole::Window);
    assert_eq!(observation.nodes[0].system_owner.as_deref(), Some("com.apple.springboard"));
    assert_eq!(observation.nodes[0].frame_in_screen_points, geometry().viewport_in_screen_points);
    assert_eq!(observation.nodes[1].system_owner, None);
}

#[test]
fn truncation_and_clipped_text_are_reported() {
    let long = "x".repeat(perception_limits::MAXIMUM_TEXT_BYTES + 50);
    let observation = observe_with(
        vec![node(1, None, Type::Application), labelled(2, 0, Type::StaticText, &long)],
        Some(IosDeviceAxTruncation::NodeLimit),
        None,
    )
    .unwrap();
    assert!(observation.truncated);
    assert_eq!(observation.truncation_reason.as_deref(), Some("node_limit,text_limit"));
    assert_eq!(observation.nodes[1].label.as_ref().map(String::len), Some(perception_limits::MAXIMUM_TEXT_BYTES));
}

#[test]
fn an_empty_walk_is_retryable() {
    assert!(observe_with(Vec::new(), None, None).unwrap_err().retryable);
}

#[test]
fn panel_conversion_follows_the_three_orientation_cases() {
    use DevicePhysicalOrientation as Held;
    assert_eq!(IosDeviceAxCoordinates::panel_point(0.25, 0.75, Held::Portrait, false), (0.25, 0.75));
    let left = IosDeviceAxCoordinates::panel_point(0.25, 0.75, Held::LandscapeLeft, true);
    assert_eq!(left, (0.25, 0.25));
    assert_eq!(IosDeviceAxCoordinates::panel_point(0.25, 0.75, Held::LandscapeRight, true), (0.75, 0.75));
    // A portrait-only app with the device on its side stays upright.
    assert_eq!(IosDeviceAxCoordinates::panel_point(0.25, 0.75, Held::LandscapeLeft, false), (0.25, 0.75));
    // The inverse undoes it.
    assert_eq!(IosDeviceAxCoordinates::ui_point(left.0, left.1, Held::LandscapeLeft, true), (0.25, 0.75));
}
