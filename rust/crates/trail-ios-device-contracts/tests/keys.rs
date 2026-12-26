#![cfg(any(target_os = "macos", target_os = "linux", windows))]

use std::collections::HashSet;

use trail_ios_device_contracts::{
    IosDeviceButtonUsage, IosDeviceGenerationJson as Json, IosDeviceInputFailure, IosDeviceKeyMap, IosDeviceKeyStroke,
    IosDeviceOrientationState, IosDeviceUntypeableCharacter,
};
use trail_runtime::{DevicePhysicalOrientation, HardwareButton, InputKey, InputKeyModifier};

const SHIFT: u16 = IosDeviceKeyMap::LEFT_SHIFT;
const OPTION: u16 = IosDeviceKeyMap::LEFT_OPTION;

fn plain(usage: u16) -> IosDeviceKeyStroke {
    IosDeviceKeyStroke::new(Vec::new(), usage)
}

fn held(modifiers: &[u16], usage: u16) -> IosDeviceKeyStroke {
    IosDeviceKeyStroke::new(modifiers.to_vec(), usage)
}

#[test]
fn one_character() {
    let cases = [
        ("a", vec![plain(0x04)]),
        ("z", vec![plain(0x1D)]),
        ("A", vec![held(&[SHIFT], 0x04)]),
        ("1", vec![plain(0x1E)]),
        ("0", vec![plain(0x27)]),
        ("@", vec![held(&[SHIFT], 0x1F)]),
        (" ", vec![plain(0x2C)]),
        ("\n", vec![plain(0x28)]),
        ("\r\n", vec![plain(0x28)]), // one character, one Return
        ("ç", vec![held(&[OPTION], 0x06)]),
        ("Ç", vec![held(&[OPTION, SHIFT], 0x06)]),
        ("é", vec![held(&[OPTION], 0x08), plain(0x08)]),
        ("Ã", vec![held(&[OPTION], 0x11), held(&[SHIFT], 0x04)]),
        ("ü", vec![held(&[OPTION], 0x18), plain(0x18)]),
    ];
    for (character, expected) in cases {
        assert_eq!(IosDeviceKeyMap::character_strokes(character), Some(expected), "{character:?}");
    }
}

#[test]
fn characters_the_us_layout_cannot_type() {
    for character in ["😀", "ñ̃", "日", "ő"] {
        assert_eq!(IosDeviceKeyMap::character_strokes(character), None, "{character:?}");
    }
}

#[test]
fn text_stops_at_its_first_untypeable_character() {
    assert_eq!(IosDeviceKeyMap::strokes("ok😀"), Err(IosDeviceUntypeableCharacter { character: "😀".into() }));
}

#[test]
fn empty_text_has_no_strokes() {
    assert_eq!(IosDeviceKeyMap::strokes(""), Ok(Vec::new()));
}

#[test]
fn every_named_key_has_its_own_usage() {
    let keys = [
        InputKey::Return,
        InputKey::DeleteBackward,
        InputKey::Tab,
        InputKey::Escape,
        InputKey::Space,
        InputKey::ArrowUp,
        InputKey::ArrowDown,
        InputKey::ArrowLeft,
        InputKey::ArrowRight,
    ];
    assert_eq!(keys.map(IosDeviceKeyMap::usage), [0x28, 0x2A, 0x2B, 0x29, 0x2C, 0x52, 0x51, 0x50, 0x4F]);
}

#[test]
fn a_key_with_modifiers_holds_each_left_hand_modifier_in_stable_order() {
    assert_eq!(IosDeviceKeyMap::stroke(InputKey::Return, &HashSet::new()), plain(0x28));
    let two = HashSet::from([InputKeyModifier::Command, InputKeyModifier::Shift]);
    assert_eq!(IosDeviceKeyMap::stroke(InputKey::Return, &two), held(&[0xE1, 0xE3], 0x28));
    let all = HashSet::from([
        InputKeyModifier::Shift,
        InputKeyModifier::Control,
        InputKeyModifier::Option,
        InputKeyModifier::Command,
    ]);
    assert_eq!(IosDeviceKeyMap::stroke(InputKey::Tab, &all), held(&[0xE1, 0xE0, 0xE2, 0xE3], 0x2B));
}

#[test]
fn each_trail_button_has_its_usage() {
    let cases = [
        (HardwareButton::VolumeUp, Some(IosDeviceButtonUsage::new(0x0C, 0xE9))),
        (HardwareButton::VolumeDown, Some(IosDeviceButtonUsage::new(0x0C, 0xEA))),
        (HardwareButton::Power, Some(IosDeviceButtonUsage::new(0x0C, 0x30))),
        (HardwareButton::Action, Some(IosDeviceButtonUsage::new(0x0B, 0x2D))),
        (HardwareButton::CameraControl, None),
    ];
    for (button, expected) in cases {
        assert_eq!(IosDeviceButtonUsage::from_button(button), expected);
    }
}

#[test]
fn an_orientation_answer_with_every_field() {
    let json = br#"{"ok":true,"orientation":"faceUp","nonFlatOrientation":"landscapeLeft","locked":true,"error":null}"#;
    assert_eq!(
        Json::decode_orientation(json),
        Ok(IosDeviceOrientationState {
            orientation: DevicePhysicalOrientation::FaceUp,
            non_flat_orientation: DevicePhysicalOrientation::LandscapeLeft,
            locked: true,
        })
    );
}

#[test]
fn an_unknown_orientation_name_stands_for_the_non_flat_one() {
    let json = br#"{"ok":true,"orientation":"sideways","error":null}"#;
    assert_eq!(
        Json::decode_orientation(json),
        Ok(IosDeviceOrientationState {
            orientation: DevicePhysicalOrientation::Unknown,
            non_flat_orientation: DevicePhysicalOrientation::Unknown,
            locked: false,
        })
    );
}

#[test]
fn an_orientation_failure_carries_its_kind_and_a_malformed_answer_is_told() {
    let json = br#"{"ok":false,"error":{"kind":"timeout","message":"m"}}"#;
    assert_eq!(Json::decode_orientation(json), Err(IosDeviceInputFailure::Timeout("m".into())));
    assert_eq!(
        Json::decode_orientation(b"nope"),
        Err(IosDeviceInputFailure::Other("The orientation reply could not be read.".into()))
    );
}
