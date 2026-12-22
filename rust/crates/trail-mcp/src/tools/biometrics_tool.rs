//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::values::*;

pub(crate) fn get_biometrics() -> Tool {
    Tool {
        name: "get_biometrics".into(),
        title: "Get biometrics".into(),
        description: "Reads the biometric state of a device: prompt (the biometric prompt on screen) or enrollment (whether a biometric is enrolled). Change it with set_biometric_enrollment or respond_biometric_prompt.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("prompt"))], &["operation"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("enrollment"))], &["operation"])]),
        annotations: support::read_only_annotations("Get biometrics"),
        output_schema: Some(schema::root_any_of(vec![schema::object(&[("active", schema::boolean()),("anchor", schema::object(&[("height", schema::number()),("width", schema::number()),("x", schema::number()),("y", schema::number())], &["x","y","width","height"])),("deviceID", schema::string()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("modality", schema::enumeration(&values::<BiometricModality>())),("purpose", schema::enumeration(&values::<BiometricPromptPurpose>())),("sessionID", schema::string())], &["deviceID","sessionID","generation","metadata","active","modality"]),schema::object(&[("deviceID", schema::string()),("enrolled", schema::boolean()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("sensor", schema::enumeration(&values::<BiometricModality>())),("sessionID", schema::string())], &["deviceID","sessionID","generation","metadata","enrolled"])])),
        meta: None,
    }
}

pub(crate) fn set_biometric_enrollment() -> Tool {
    Tool {
        name: "set_biometric_enrollment".into(),
        title: "Set biometric enrollment".into(),
        description: "Enrolls or removes the device's biometric (set_enrollment).".into(),
        input_schema: schema::root_object(
            &[
                ("deviceId", support::device_id_schema()),
                ("enrolled", schema::boolean()),
                ("operation", schema::constant_string("set_enrollment")),
            ],
            &["enrolled"],
        ),
        annotations: support::mutating_annotations("Set biometric enrollment", false, true),
        output_schema: Some(schema::root_object(
            &[
                ("deviceID", schema::string()),
                ("enrolled", schema::boolean()),
                ("generation", schema::integer_range(Some(0), None)),
                ("metadata", common::response_metadata()),
                (
                    "sensor",
                    schema::enumeration(&values::<BiometricModality>()),
                ),
                ("sessionID", schema::string()),
            ],
            &[
                "deviceID",
                "sessionID",
                "generation",
                "metadata",
                "enrolled",
            ],
        )),
        meta: None,
    }
}

pub(crate) fn respond_biometric_prompt() -> Tool {
    Tool {
        name: "respond_biometric_prompt".into(),
        title: "Respond to biometric prompt".into(),
        description: "Answers the biometric prompt on screen with a match or non-match (respond). A prompt with purpose enrollment is the device's Settings enrolling a fingerprint (the user enrolling by hand): match touches the sensor once per call, repeat until Settings finishes; non-match does not apply.".into(),
        input_schema: schema::root_object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("respond")),("outcome", schema::enumeration(&["match","non-match"]))], &["outcome"]),
        annotations: support::mutating_annotations("Respond to biometric prompt", false, false),
        output_schema: Some(schema::root_object(&[("deviceID", schema::string()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("outcome", schema::enumeration(&["match","non-match"])),("sessionID", schema::string())], &["deviceID","sessionID","generation","metadata","outcome"])),
        meta: None,
    }
}
