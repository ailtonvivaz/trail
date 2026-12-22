use serde_json::{Value, json};

use crate::basics::DeviceShellFrameDiagnosis;

fn read(value: Value) -> bool {
    let wire: trail_api::DeviceShellFrameDiagnosis = serde_json::from_value(value).unwrap();
    DeviceShellFrameDiagnosis::try_from(wire).is_ok()
}

fn diagnosis(state: &str, repair: bool, reason: bool) -> Value {
    let mut value = json!({"deviceId": "android-emulator:Pixel", "state": state, "hardwareModel": "pixel_9"});
    if repair {
        value["repair"] =
            json!({"configPath": "/avd/config.ini", "lines": ["skin.name=pixel_9"], "skinPath": "/skins/pixel_9"});
    }
    if reason {
        value["unrepairableReason"] = json!("noHardwareProfile");
    }
    value
}

#[test]
fn a_device_with_its_frame_has_neither_a_repair_nor_a_reason() {
    for state in ["available", "frameDisabled"] {
        assert!(read(diagnosis(state, false, false)), "{state}");
        assert!(!read(diagnosis(state, true, false)), "{state}");
        assert!(!read(diagnosis(state, false, true)), "{state}");
    }
}

#[test]
fn a_missing_frame_has_either_a_repair_or_a_reason() {
    for state in ["skinNotDeclared", "skinPathMissing", "noHardwareProfile", "configUnreadable"] {
        assert!(read(diagnosis(state, true, false)), "{state}");
        assert!(read(diagnosis(state, false, true)), "{state}");
        assert!(!read(diagnosis(state, false, false)), "{state}");
        assert!(!read(diagnosis(state, true, true)), "{state}");
    }
}
