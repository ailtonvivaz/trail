//! Node validation and the settings catalog.

mod support;

use support::*;
use trail_base::TrailErrorCode;
use trail_tools::*;

use AccessibilitySettingKey as Key;

#[test]
fn secure_nodes_cannot_expose_values() {
    let secure = AccessibilityNodeInit {
        value: text("secret"),
        secure: true,
        ..init(0, None, 0, "AXSecureTextField")
    };
    assert!(AccessibilityNode::new(secure).is_err());
}

#[test]
fn hierarchy_is_bounded_and_pre_order() {
    assert!(
        AccessibilityNode::new(AccessibilityNodeInit {
            index: 1,
            parent_index: Some(1),
            depth: 1,
            ..Default::default()
        })
        .is_err()
    );
    assert!(
        AccessibilityNode::new(AccessibilityNodeInit {
            depth: accessibility_limits::MAXIMUM_DEPTH + 1,
            ..Default::default()
        })
        .is_err()
    );
}

#[test]
fn only_a_checkable_node_carries_a_check_state() {
    let with = |checkable, checked| {
        AccessibilityNode::new(AccessibilityNodeInit {
            checkable,
            checked,
            ..Default::default()
        })
    };
    assert!(with(None, Some(true)).is_err());
    assert!(with(Some(false), Some(false)).is_err());
    assert_eq!(with(Some(true), Some(false)).unwrap().checked, Some(false));
}

#[test]
fn unobserved_semantic_flags_are_omitted_from_json() {
    let plain = node(AccessibilityNodeInit {
        label: text("Hi"),
        ..init(0, None, 0, "AXStaticText")
    });
    let json = serde_json::to_string(&plain).unwrap();
    assert!(!json.contains("heading"));
    assert!(!json.contains("checkable"));
    assert!(!json.contains("checked"));

    let observed = node(AccessibilityNodeInit {
        heading: Some(true),
        checkable: Some(false),
        ..init(0, None, 0, "AXHeading")
    });
    let object = serde_json::to_value(&observed).unwrap();
    assert_eq!(object["heading"], true);
    assert_eq!(object["checkable"], false);
    assert!(object.get("checked").is_none());
    let decoded: AccessibilityNode = serde_json::from_value(object).unwrap();
    assert_eq!(decoded, observed);
}

#[test]
fn ios_settings_catalog_is_canonical_and_validates_values() {
    let catalog = AccessibilitySettingsCatalog::ios();
    let keys: Vec<Key> = catalog.iter().map(|d| d.key).collect();
    assert!(AccessibilitySettingsCatalog::is_canonical(&keys));
    assert!(!keys.contains(&Key::DisplaySize));
    let text_size = catalog.iter().find(|d| d.key == Key::TextSize).unwrap();
    assert_eq!(text_size.accepted_values[0], "XS");
    AccessibilitySettingsCatalog::validate(Key::TextSize, "AX2", &catalog).unwrap();
    assert!(AccessibilitySettingsCatalog::validate(Key::ReduceMotion, "maybe", &catalog).is_err());
    let error =
        AccessibilitySettingsCatalog::validate(Key::DisplaySize, "420", &catalog).unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
}

fn state(key: Key, value: &str) -> AccessibilitySettingState {
    AccessibilitySettingState::new(key, text(value), true, None).unwrap()
}

#[test]
fn a_payload_follows_its_own_catalog_in_canonical_order() {
    let payload = |size: &str| {
        AccessibilitySettingsPayload::new(
            AccessibilitySettingsReadMode::Fast,
            AccessibilitySettingsCatalog::ios(),
            vec![
                state(Key::Appearance, "dark"),
                state(Key::TextSize, size),
                state(Key::IncreaseContrast, "off"),
            ],
        )
    };
    assert_eq!(payload("L").unwrap().settings.len(), 3);
    assert!(payload("large").is_err());
    assert!(!AccessibilitySettingsCatalog::is_canonical(&[
        Key::TextSize,
        Key::Appearance
    ]));
    assert!(!AccessibilitySettingsCatalog::is_canonical(&[
        Key::Appearance,
        Key::Appearance
    ]));
    assert!(AccessibilitySettingsCatalog::is_canonical(&[
        Key::Appearance,
        Key::DisplaySize,
        Key::ColorFilter
    ]));
}

#[test]
fn unsupported_settings_retain_their_reason() {
    let state =
        AccessibilitySettingState::new(Key::BoldText, None, false, text("symbol unavailable"))
            .unwrap();
    assert_eq!(state.value, None);
    assert_eq!(state.reason.as_deref(), Some("symbol unavailable"));
}
