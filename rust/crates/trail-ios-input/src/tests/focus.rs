use trail_ios_shared::{IosAccessibilityCandidate, IosAccessibilityRoles, IosFieldEditor, IosFocusMiss};
use trail_runtime::{
    ElementSignature, ElementTarget, ElementTargetSelectors, GroundedElement, PerceptionRole, ScreenPoint,
};

use super::{geometry, rect};
use crate::{IosAccessibilityFocus as Focus, IosAccessibilityTree, IosAccessibilityTreeNode};

const APP: &str = "com.example.app";
const EDITING: u64 = 1 << 21;

fn field(role: &str, focused: Option<bool>) -> IosAccessibilityCandidate {
    IosAccessibilityCandidate {
        role: Some(role.to_owned()),
        label: Some("Origem".to_owned()),
        frame_in_screen_points: Some(rect(20.0, 200.0, 360.0, 120.0)),
        activation_point_in_screen_points: Some(ScreenPoint::new(200.0, 260.0).unwrap()),
        enabled: Some(true),
        focused,
        ..Default::default()
    }
}

fn editor() -> IosFieldEditor {
    let selectors = ElementTargetSelectors { accessibility_identifier: Some("A".to_owned()), ..Default::default() };
    let grounding = GroundedElement {
        element_id: "field".to_owned(),
        signature: ElementSignature {
            role: PerceptionRole::TextField,
            platform_role: "AXTextField".to_owned(),
            accessibility_identifier: Some("A".to_owned()),
            label: None,
            value: None,
            frame_in_screen_points: rect(10.0, 20.0, 100.0, 40.0),
        },
        activation_point_in_screen_points: None,
        enabled: true,
        focused: None,
        placeholder: None,
        descendants: Vec::new(),
        ancestors: Vec::new(),
        keyboard_shown: None,
        accessibility_hint: None,
    };
    IosFieldEditor::new(&ElementTarget::new(selectors).unwrap(), &grounding).unwrap()
}

fn node(index: usize, identifier: Option<&str>, focused: bool, pid: i32) -> IosAccessibilityTreeNode {
    IosAccessibilityTreeNode {
        index,
        candidate: IosAccessibilityCandidate {
            role: Some("AXTextField".to_owned()),
            identifier: identifier.map(str::to_owned),
            enabled: Some(true),
            focused: Some(focused),
            ..Default::default()
        },
        traits_raw: Some(if focused { EDITING } else { 0 }),
        process_id: Some(pid),
        ..Default::default()
    }
}

fn tree(nodes: Vec<IosAccessibilityTreeNode>, truncated: bool, bundle: &str) -> IosAccessibilityTree {
    let reason = truncated.then(|| "limit".to_owned());
    let mut tree = IosAccessibilityTree::new(geometry(402.0, 874.0), nodes, Some(1), reason);
    tree.root_bundle_identifier = Some(bundle.to_owned());
    tree
}

// React Native gives some views an empty `accessibilityIdentifier`. The snapshot reads it as no
// identifier, so the field's containers there are none.
#[test]
fn a_container_with_an_empty_identifier_is_no_container() {
    let mut group = node(0, Some(""), false, 1);
    group.candidate.role = Some("AXGroup".to_owned());
    let mut child = node(1, Some("A"), true, 1);
    child.parent_index = Some(0);
    let tree = tree(vec![group, child], false, APP);
    let receiver = Focus::focus_receiver(&tree, &editor(), APP).unwrap();
    assert_eq!(receiver.candidate.identifier.as_deref(), Some("A"));
}

#[test]
fn only_a_single_editor_in_the_selected_process_may_receive_a_simulator_fill() {
    let receiver = |ids: &[&str], pid: i32, truncated: bool| {
        let nodes = ids.iter().enumerate().map(|(index, id)| node(index, Some(id), true, pid)).collect();
        let tree = tree(nodes, truncated, APP);
        Focus::receiver(&tree, &editor(), APP).and_then(|node| node.candidate.identifier.clone())
    };
    assert_eq!(receiver(&["A"], 1, false).as_deref(), Some("A"));
    assert_eq!(receiver(&["B"], 1, false), None);
    assert_eq!(receiver(&["A", "B"], 1, false), None);
    assert_eq!(receiver(&["A", "A"], 1, false), None);
    assert_eq!(receiver(&["A"], 2, false), None);
    assert_eq!(receiver(&["A"], 1, true), None);
}

#[test]
fn a_focus_that_is_not_proven_names_the_check_that_failed() {
    let miss = |fields: &[(Option<&str>, bool)], pid: i32, truncated: bool, bundle: &str| {
        let nodes = fields.iter().enumerate().map(|(index, &(id, editing))| node(index, id, editing, pid)).collect();
        Focus::focus_receiver(&tree(nodes, truncated, bundle), &editor(), APP).err()
    };
    let a = (Some("A"), true);
    assert_eq!(miss(&[a], 1, false, APP), None);
    assert_eq!(miss(&[a], 1, false, "com.example.other"), Some(IosFocusMiss::OtherApplication));
    assert_eq!(miss(&[a], 1, true, APP), Some(IosFocusMiss::TreeTruncated));
    assert_eq!(miss(&[(Some("A"), false)], 1, false, APP), Some(IosFocusMiss::NoFocusHolder));
    // A wrapper and its inner field both reporting focus.
    assert_eq!(miss(&[a, (None, true)], 1, false, APP), Some(IosFocusMiss::SeveralFocusHolders));
    assert_eq!(miss(&[a, (Some("A"), false)], 1, false, APP), Some(IosFocusMiss::IdentifierNotUnique));
    assert_eq!(
        miss(&[(Some("A"), false), (Some("B"), true)], 1, false, APP),
        Some(IosFocusMiss::FocusOnAnotherElement)
    );
    assert_eq!(miss(&[a], 2, false, APP), Some(IosFocusMiss::OtherProcess));
}

// Tapping a focused field opens the edit menu; a web text area reports AXFocused with no keyboard.
#[test]
fn a_field_that_already_has_focus_is_not_tapped_again_anything_else_is() {
    assert!(!Focus::needs_tap(&field("AXTextField", Some(true)), true));
    assert!(Focus::needs_tap(&field("AXTextField", Some(false)), true));
    assert!(Focus::needs_tap(&field("AXTextField", None), true));
    assert!(Focus::needs_tap(&field("AXButton", Some(true)), true));
    assert!(Focus::needs_tap(&field("AXTextArea", Some(true)), false));
}

#[test]
fn focus_is_proven_by_a_text_field_reporting_it_with_the_keyboard_on_screen() {
    let holder = |candidates: &[IosAccessibilityCandidate], key_trait: bool| {
        let mut nodes: Vec<IosAccessibilityTreeNode> = candidates
            .iter()
            .enumerate()
            .map(|(index, candidate)| IosAccessibilityTreeNode {
                index,
                candidate: candidate.clone(),
                ..Default::default()
            })
            .collect();
        if key_trait {
            // The host source gives keys as AXButton carrying the keyboardKey trait.
            nodes.push(IosAccessibilityTreeNode {
                index: nodes.len(),
                candidate: IosAccessibilityCandidate {
                    role: Some("AXButton".to_owned()),
                    label: Some("q".to_owned()),
                    ..Default::default()
                },
                traits_raw: Some(IosAccessibilityRoles::KEYBOARD_KEY_TRAIT_BIT),
                ..Default::default()
            });
        }
        let tree = IosAccessibilityTree::new(geometry(402.0, 874.0), nodes, None, None);
        Focus::text_focus_holder(&tree).cloned()
    };
    let mut button = field("AXButton", Some(true));
    button.label = Some("Save".to_owned());
    assert_eq!(holder(&[button.clone(), field("AXTextField", Some(false))], true), None);
    let focused = field("AXTextField", Some(true));
    assert_eq!(holder(&[button.clone(), focused.clone()], true), Some(focused.clone()));
    // AXFocused without the keyboard is not focus keys reach (web text area).
    assert_eq!(holder(&[button, focused.clone()], false), None);
    // With VoiceOver (or a hardware keyboard) no keyboard is on screen; the field's own isEditing
    // trait is the first responder being edited.
    let editing = IosAccessibilityTree::new(
        geometry(402.0, 874.0),
        vec![IosAccessibilityTreeNode { candidate: focused.clone(), traits_raw: Some(EDITING), ..Default::default() }],
        None,
        None,
    );
    assert_eq!(Focus::text_focus_holder(&editing), Some(&focused));
}
