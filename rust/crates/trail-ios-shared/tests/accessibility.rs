use trail_base::TrailError;
use trail_ios_shared::{
    IosAccessibilityActivation as Activation, IosAccessibilityCandidate as Candidate,
    IosAccessibilityCandidateMatching as Matching, IosAccessibilityFill as Fill, IosAccessibilityRawValue as Raw,
    IosAccessibilityRoles as Roles, IosAccessibilitySemanticFlags as Flags, IosAutomationElementType as Type,
    IosFieldEditor,
};
use trail_runtime::{
    ElementSignature, ElementTarget, ElementTargetSelectors, GroundedElement, PerceptionRole as Role, ScreenGeometry,
    ScreenPoint, ScreenRect,
};
use trail_tools::{AccessibilityNode, AccessibilityNodeInit, accessibility_limits};

fn field(role: &str, value: Option<&str>, placeholder: Option<&str>, secure: bool) -> Candidate {
    Candidate {
        role: Some(role.to_owned()),
        label: Some("Origem".to_owned()),
        value: value.map(str::to_owned),
        frame_in_screen_points: Some(ScreenRect::new(20.0, 200.0, 360.0, 120.0).unwrap()),
        activation_point_in_screen_points: Some(ScreenPoint::new(200.0, 260.0).unwrap()),
        enabled: Some(true),
        placeholder: placeholder.map(str::to_owned),
        secure,
        ..Candidate::default()
    }
}

fn identified(identifier: &str) -> ElementTarget {
    ElementTarget::new(ElementTargetSelectors {
        accessibility_identifier: Some(identifier.to_owned()),
        ..Default::default()
    })
    .unwrap()
}

fn labelled(label: &str) -> ElementTarget {
    ElementTarget::new(ElementTargetSelectors { label: Some(label.to_owned()), ..Default::default() }).unwrap()
}

#[test]
fn a_targeted_edit_requires_the_same_enabled_identifier_and_role() {
    let frame = ScreenRect::new(0.0, 0.0, 100.0, 40.0).unwrap();
    let grounding = GroundedElement {
        element_id: "field".to_owned(),
        signature: ElementSignature {
            role: Role::TextField,
            platform_role: "AXTextField".to_owned(),
            accessibility_identifier: Some("A".to_owned()),
            label: None,
            value: None,
            frame_in_screen_points: frame,
        },
        activation_point_in_screen_points: None,
        enabled: true,
        focused: Some(true),
        placeholder: None,
        descendants: Vec::new(),
        ancestors: Vec::new(),
        keyboard_shown: None,
        accessibility_hint: None,
    };
    let editor = IosFieldEditor::new(&identified("A"), &grounding).unwrap();
    for identifier in ["A", "B"] {
        let candidate = Candidate {
            role: Some("AXTextField".to_owned()),
            identifier: Some(identifier.to_owned()),
            frame_in_screen_points: Some(frame),
            enabled: Some(true),
            focused: Some(true),
            ..Candidate::default()
        };
        assert_eq!(editor.matches(&candidate, None), identifier == "A");
        assert!(!editor.matches(&candidate, Some(1 << 24)));
    }
    let refused: Result<_, TrailError> = IosFieldEditor::new(&identified("B"), &grounding);
    assert_eq!(refused, Err(IosFieldEditor::unidentified()));
}

#[test]
fn only_text_entry_elements_can_be_filled() {
    assert!(Fill::is_text_entry(&field("AXTextField", None, None, false)));
    assert!(Fill::is_text_entry(&field("AXTextArea", None, None, false)));
    assert!(Fill::is_text_entry(&field("AXSecureTextField", None, None, true)));
    assert!(!Fill::is_text_entry(&field("AXButton", None, None, false)));
}

#[test]
fn a_free_text_query_finds_a_text_field_by_what_it_shows() {
    let content = "Florianopolis - FLN";
    let by_content = labelled(content);
    assert!(Matching::matches(&by_content, &field("AXTextField", Some(content), None, false)));
    assert!(Matching::matches(&labelled("Cidade"), &field("AXTextField", None, Some("Cidade"), false)));
    // A secure field's content is never read, and a button's value is not visible text.
    assert!(!Matching::matches(&by_content, &field("AXSecureTextField", Some(content), None, true)));
    assert!(!Matching::matches(&by_content, &field("AXButton", Some(content), None, false)));
}

#[test]
fn trait_overrides_apply_in_order_key_secure_link_activity() {
    let key = Roles::KEYBOARD_KEY_TRAIT_BIT;
    let link = Roles::LINK_TRAIT_BIT;
    let updates = Roles::UPDATES_FREQUENTLY_TRAIT_BIT;
    assert_eq!(Roles::applying_traits(Role::Button, false, false, Some(key | link)), Role::Key);
    assert_eq!(Roles::applying_traits(Role::TextField, true, false, None), Role::SecureTextField);
    assert_eq!(Roles::applying_traits(Role::Button, false, false, Some(link)), Role::Link);
    assert_eq!(Roles::applying_traits(Role::Text, false, false, Some(link)), Role::Text);
    assert_eq!(Roles::applying_traits(Role::Other, false, true, Some(updates)), Role::ProgressIndicator);
    assert_eq!(Roles::applying_traits(Role::Other, false, false, Some(updates)), Role::Other);
    assert_eq!(Roles::applying_traits(Role::Image, false, false, None), Role::Image);
}

#[test]
fn the_string_role_mapping_goes_through_the_same_function() {
    assert_eq!(Roles::canonical(Some("AXButton"), None, Some(1 << 1)), Role::Link);
    assert_eq!(Roles::canonical(Some("AXGenericElement"), None, Some(1 << 9)), Role::ProgressIndicator);
    assert_eq!(Roles::canonical(Some("AXTextField"), Some("AXSecureTextField"), None), Role::SecureTextField);
    assert_eq!(Roles::canonical(Some("AXFoo"), None, None), Role::Other);
}

#[test]
fn an_activation_point_inside_the_viewport_maps_and_a_frame_off_screen_refuses() {
    let viewport = ScreenRect::new(0.0, 0.0, 400.0, 800.0).unwrap();
    let geometry = ScreenGeometry::new(viewport, None, 3.0, None, None, None).unwrap();
    let point = |x, y| Some(ScreenPoint::new(x, y).unwrap());
    let frame = |y| Some(ScreenRect::new(0.0, y, 400.0, 40.0).unwrap());
    let on_screen = Activation::normalized_point(point(200.0, 400.0), frame(380.0), &geometry).unwrap();
    assert_eq!((on_screen.x, on_screen.y), (0.5, 0.5));
    assert_eq!(Activation::normalized_point(point(0.0, 0.0), frame(1000.0), &geometry), None);
    assert_eq!(Activation::normalized_position(None, &geometry), None);
    assert_eq!(Activation::normalized_position(point(400.0, 1600.0), &geometry).map(|at| at.1), Some(2.0));
}

fn flags(heading: Option<bool>, checkable: Option<bool>, checked: Option<bool>) -> Flags {
    Flags { heading, checkable, checked }
}

#[test]
fn trait_bits_match_the_ios_sdk_values() {
    assert_eq!(accessibility_limits::HEADER_TRAIT_BIT, 65_536);
    assert_eq!(accessibility_limits::TOGGLE_BUTTON_TRAIT_BIT, 9_007_199_254_740_992);
}

#[test]
fn a_header_trait_or_heading_role_mark_a_heading() {
    let header = Flags::read(Some("AXStaticText"), None, Some(1 << 16 | 1 << 6), None);
    assert_eq!(header, flags(Some(true), Some(false), None));
    assert_eq!(Flags::read(Some("AXHeading"), None, None, None).heading, Some(true));
    assert_eq!(Flags::read(Some("AXStaticText"), None, Some(1 << 6), None).heading, Some(false));
}

#[test]
fn without_traits_nothing_is_observed_but_an_explicit_role() {
    let read = Flags::read(Some("AXStaticText"), None, None, Some(Raw::Text("Hello")));
    assert_eq!(read, flags(None, None, None));
}

#[test]
fn a_switch_reports_its_check_state_from_its_value() {
    let on = Flags::read(Some("AXCheckBox"), Some("AXToggle"), Some(1 << 53), Some(Raw::Number(1.0)));
    assert_eq!(on, flags(Some(false), Some(true), Some(true)));
    let off = Flags::read(Some("AXCheckBox"), None, Some(0), Some(Raw::Text("0")));
    assert_eq!(off, flags(Some(false), Some(true), Some(false)));
    let toggle_trait = Flags::read(Some("AXButton"), None, Some(1 << 53 | 1), None);
    assert_eq!(toggle_trait, flags(Some(false), Some(true), None));
    let no_traits = Flags::read(Some("AXSwitch"), None, None, Some(Raw::Number(1.0)));
    assert_eq!(no_traits, flags(None, Some(true), Some(true)));
}

#[test]
fn values_that_are_not_a_check_state_stay_unobserved() {
    let read = |value| Flags::read(Some("AXCheckBox"), None, Some(0), Some(value)).checked;
    assert_eq!(read(Raw::Text("mixed")), None);
    assert_eq!(read(Raw::Number(2.0)), None);
}

#[test]
fn only_checkable_nodes_carry_a_check_state() {
    let button = Flags::read(Some("AXButton"), None, Some(1), Some(Raw::Text("1")));
    assert_eq!(button, flags(Some(false), Some(false), None));
    let radio = Flags::read(Some("AXRadioButton"), None, Some(1 << 3), Some(Raw::Number(1.0)));
    assert_eq!(radio.checkable, Some(false));
    assert_eq!(radio.checked, None);
}

#[test]
fn the_node_built_from_the_flags_satisfies_the_tree_contract() {
    let read = Flags::read(Some("AXCheckBox"), None, Some(0), Some(Raw::Number(1.0)));
    let node = AccessibilityNode::new(AccessibilityNodeInit {
        role: Some("AXCheckBox".to_owned()),
        value: Some("1".to_owned()),
        heading: read.heading,
        checkable: read.checkable,
        checked: read.checked,
        ..Default::default()
    })
    .unwrap();
    assert_eq!(node.checked, Some(true));
}

#[test]
fn raw_values_are_the_public_element_type_values() {
    let table = [
        (Type::Any, 0),
        (Type::Other, 1),
        (Type::Application, 2),
        (Type::Group, 3),
        (Type::Window, 4),
        (Type::Button, 9),
        (Type::Keyboard, 19),
        (Type::Key, 20),
        (Type::TabBar, 22),
        (Type::Table, 26),
        (Type::Slider, 33),
        (Type::ProgressIndicator, 35),
        (Type::Picker, 38),
        (Type::Switch, 40),
        (Type::Link, 42),
        (Type::Image, 43),
        (Type::SearchField, 45),
        (Type::ScrollView, 46),
        (Type::StaticText, 48),
        (Type::TextField, 49),
        (Type::SecureTextField, 50),
        (Type::TextView, 52),
        (Type::Menu, 53),
        (Type::MenuItem, 54),
        (Type::WebView, 58),
        (Type::Cell, 75),
        (Type::Stepper, 79),
        (Type::Tab, 80),
        (Type::StatusItem, 82),
    ];
    for (element, raw) in table {
        assert_eq!(element.raw_value(), raw, "{element:?}");
        assert_eq!(Type::from_raw_value(raw), Some(element));
    }
    assert_eq!(Type::ALL.len(), 83);
    assert!(Type::ALL.iter().map(|element| element.raw_value()).eq(0..=82));
}

#[test]
fn canonical_roles_follow_the_simulators_decisions() {
    let table = [
        (Type::Application, Role::Application),
        (Type::Window, Role::Window),
        (Type::Button, Role::Button),
        (Type::StaticText, Role::Text),
        (Type::TextField, Role::TextField),
        (Type::SecureTextField, Role::SecureTextField),
        (Type::TextView, Role::TextArea),
        (Type::SearchField, Role::SearchField),
        (Type::Switch, Role::Switch),
        (Type::CheckBox, Role::Switch),
        (Type::Slider, Role::Slider),
        (Type::Link, Role::Link),
        (Type::Image, Role::Image),
        (Type::Table, Role::List),
        (Type::CollectionView, Role::List),
        (Type::Cell, Role::ListItem),
        (Type::ScrollView, Role::ScrollView),
        (Type::TabBar, Role::TabBar),
        (Type::Tab, Role::Tab),
        (Type::Picker, Role::Picker),
        (Type::ProgressIndicator, Role::ProgressIndicator),
        (Type::ActivityIndicator, Role::ProgressIndicator),
        (Type::Menu, Role::Menu),
        (Type::MenuItem, Role::MenuItem),
        (Type::Keyboard, Role::Keyboard),
        (Type::Key, Role::Key),
        (Type::Other, Role::Other),
        (Type::Group, Role::Other),
        (Type::Any, Role::Other),
        (Type::WebView, Role::Other),
    ];
    for (element, role) in table {
        assert_eq!(element.canonical_role(), role, "{element:?}");
    }
    assert_eq!(Type::canonical_role_for_raw_value(999), Role::Other);
}
