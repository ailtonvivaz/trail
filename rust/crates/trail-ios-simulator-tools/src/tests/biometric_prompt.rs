use trail_tools::{AccessibilityNode, AccessibilityNodeInit, BiometricModality};

use crate::biometrics::biometric_prompt;

fn node(role: &str, label: &str, identifier: Option<&str>) -> AccessibilityNode {
    AccessibilityNode::new(AccessibilityNodeInit {
        role: Some(role.to_owned()),
        label: Some(label.to_owned()),
        identifier: identifier.map(str::to_owned),
        ..Default::default()
    })
    .unwrap()
}

fn modality(nodes: &[AccessibilityNode]) -> Option<BiometricModality> {
    biometric_prompt(nodes).map(|(modality, _)| modality)
}

#[test]
fn the_touch_id_sheet_is_found_by_its_glyph_identifier() {
    let nodes =
        [node("AXStaticText", "Authenticate in Example App", None), node("AXImage", "Touch Id", Some("touchid"))];
    let (modality, anchor) = biometric_prompt(&nodes).unwrap();
    assert_eq!(modality, BiometricModality::Fingerprint);
    assert_eq!(anchor.identifier.as_deref(), Some("touchid"));
}

#[test]
fn the_brand_inside_localized_text_is_not_a_signal() {
    assert_eq!(modality(&[node("AXStaticText", "Use o Touch ID para continuar com Example App.", None)]), None);
    assert_eq!(modality(&[node("AXImage", "Face ID", None)]), None);
    assert_eq!(modality(&[node("AXImage", "Face ID", Some("faceid"))]), Some(BiometricModality::Face));
}

#[test]
fn a_local_authentication_element_alone_is_a_prompt_of_unknown_modality() {
    let cancel = "com.apple.localauthentication.ax.authentication.button.cancel";
    assert_eq!(modality(&[node("AXButton", "Cancel", Some(cancel))]), Some(BiometricModality::Unknown));
    assert_eq!(modality(&[node("AXButton", "Cancel", None)]), None);
}

#[test]
fn authentication_service_text_without_an_identifier_is_detected_only_by_owner() {
    let text = node("AXStaticText", "Face ID", None);
    for owner in ["com.example.app", "com.apple.springboard", "com.apple.LocalAuthenticationUIService.example"] {
        assert_eq!(modality(&[text.with_application_id(Some(owner.into()))]), None);
    }
    let prompt = text.with_application_id(Some("com.apple.LocalAuthenticationUIService".into()));
    assert_eq!(modality(std::slice::from_ref(&prompt)), Some(BiometricModality::Unknown));
    let glyph = node("AXImage", "Face ID", Some("faceid"));
    assert_eq!(modality(&[prompt, glyph]), Some(BiometricModality::Face));
}
