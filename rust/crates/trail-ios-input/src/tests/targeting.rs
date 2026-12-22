//! The shared targeting rules, with the values measured on the Simulator.

use trail_ios_shared::{IosAccessibilityElementTargeting as Targeting, IosAccessibilityRoles};
use trail_runtime::{ElementSignature, GroundedElement, PerceptionRole, ScreenPoint, ScreenRect};

use super::{geometry, rect};

fn signature(role: PerceptionRole, platform_role: &str, label: Option<&str>, frame: ScreenRect) -> ElementSignature {
    ElementSignature {
        role,
        platform_role: platform_role.to_owned(),
        accessibility_identifier: None,
        label: label.map(str::to_owned),
        value: None,
        frame_in_screen_points: frame,
    }
}

fn grounding(signature: ElementSignature, activation: Option<(f64, f64)>) -> GroundedElement {
    GroundedElement {
        element_id: "node-1".to_owned(),
        signature,
        activation_point_in_screen_points: activation.map(|(x, y)| ScreenPoint::new(x, y).unwrap()),
        enabled: true,
        focused: None,
        placeholder: None,
        descendants: Vec::new(),
        ancestors: Vec::new(),
        keyboard_shown: None,
        accessibility_hint: None,
    }
}

fn toggle(frame: ScreenRect, activation: (f64, f64)) -> GroundedElement {
    grounding(signature(PerceptionRole::Switch, "AXCheckBox", Some("Texto em Negrito"), frame), Some(activation))
}

#[test]
fn the_point_is_the_elements_own_activation_point_not_the_centre_of_its_frame() {
    // A Settings switch row: the frame is the whole row, the switch is on the right.
    let row = toggle(rect(36.0, 146.0, 330.0, 28.0), (336.5, 160.3));
    let point = Targeting::normalized_activation_point(&row, &geometry(402.0, 874.0)).unwrap();
    assert!((point.x - 336.5 / 402.0).abs() < 0.0001);
}

#[test]
fn an_element_scrolled_away_has_no_point_its_frame_proves_it() {
    let screen = geometry(402.0, 874.0);
    let row = toggle(rect(36.0, 1084.0, 330.0, 28.0), (0.0, 0.0));
    assert!(Targeting::normalized_activation_point(&row, &screen).is_none());
    let below = toggle(rect(16.0, 850.0, 370.0, 52.0), (201.0, 876.0));
    assert!(Targeting::normalized_activation_point(&below, &screen).is_none());
    assert!(Targeting::normalized_activation_position(&below, &screen).unwrap().1 > 1.0);
}

#[test]
fn a_field_that_reports_the_origin_while_editing_is_acted_on_inside_its_own_frame() {
    let screen = geometry(402.0, 874.0);
    let field = toggle(rect(16.0, 94.0, 370.0, 34.0), (0.0, 0.0));
    let point = Targeting::normalized_activation_point(&field, &screen).unwrap();
    assert!((point.x - 201.0 / 402.0).abs() < 0.0001);
    assert!((point.y - 111.0 / 874.0).abs() < 0.0001);
    // An element whose frame holds the corner keeps the (0, 0) it reports.
    let corner = toggle(rect(0.0, 0.0, 44.0, 44.0), (0.0, 0.0));
    let corner = Targeting::normalized_activation_point(&corner, &screen).unwrap();
    assert_eq!((corner.x, corner.y), (0.0, 0.0));
}

#[test]
fn a_hit_on_the_tab_bar_is_not_the_button_under_it_a_hit_on_its_own_text_is() {
    use PerceptionRole as Role;
    let text = |label, frame| signature(Role::Text, "AXStaticText", Some(label), frame);
    let mut own = signature(Role::Button, "AXButton", Some("Accessibility"), rect(16.0, 798.0, 370.0, 52.0));
    own.accessibility_identifier = Some("accessibility.entry".to_owned());
    let mut button = grounding(own, Some((201.0, 824.0)));
    button.descendants = vec![text("Accessibility detail", rect(30.0, 810.0, 120.0, 20.0))];
    let hit = |occupant: &ElementSignature| button.is_hit(occupant, None);

    assert!(!hit(&signature(Role::Tab, "AXRadioButton", Some("Fixtures"), rect(100.0, 800.0, 90.0, 50.0))));
    assert!(hit(&button.signature));
    assert!(hit(&button.descendants[0]));
    assert!(hit(&signature(Role::Other, "AXGroup", None, rect(16.0, 798.0, 370.0, 52.0))));
    // The cell's own title, left out of the tree with the element's other parts.
    assert!(hit(&text("Accessibility", rect(60.0, 812.0, 50.0, 22.0))));
    // A toast's label drawn inside the cell is not the cell's text: it covers the cell.
    assert!(!hit(&text("Saved", rect(60.0, 812.0, 280.0, 22.0))));
    // The icon of an icon-only control is named by its symbol, not by the control's label.
    assert!(hit(&signature(Role::Image, "AXImage", Some("chevron.right"), rect(360.0, 816.0, 12.0, 16.0))));
    // A text reaching outside the element is not its part.
    assert!(!hit(&text("Saved", rect(0.0, 600.0, 402.0, 274.0))));
}

#[test]
fn a_sibling_control_covering_the_entire_button_still_takes_the_hit() {
    let frame = rect(16.0, 690.0, 370.0, 64.0);
    let mut own = signature(PerceptionRole::Button, "AXButton", Some("Network"), frame);
    own.accessibility_identifier = Some("network.entry".to_owned());
    let mut overlay = signature(PerceptionRole::Button, "AXButton", Some("Dismiss"), frame);
    overlay.accessibility_identifier = Some("overlay.dismiss".to_owned());
    assert!(!grounding(own, None).is_hit(&overlay, None));
}

#[test]
fn one_role_mapping_for_perception_and_for_a_targets_role_filter() {
    let role = IosAccessibilityRoles::canonical;
    assert_eq!(role(Some("AXRadioButton"), None, None), PerceptionRole::Tab);
    assert_eq!(role(Some("AXCheckBox"), None, None), PerceptionRole::Switch);
    assert_eq!(role(Some("AXTextField"), Some("AXSecureTextField"), None), PerceptionRole::SecureTextField);
    assert_eq!(role(Some("AXButton"), None, Some(0x2_0000_0030)), PerceptionRole::Key);
    assert_eq!(role(Some("AXGenericElement"), None, None), PerceptionRole::Other);
}
