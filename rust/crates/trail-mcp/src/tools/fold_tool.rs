//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::values::*;
use serde_json::Value;
use serde_json::json;

pub(crate) fn get_fold() -> Tool {
    Tool {
        name: "get_fold".into(),
        title: "Read device fold".into(),
        description: "Reads the hinge of a foldable device (iPhone Duo, Pixel Fold): the lit panel's posture, the hinge angle, the physical orientation, the named pose and supportedPoses (the poses this device can hold; a Pixel Fold has no tent). Move it with set_fold. Single-panel devices fail capability_unavailable.".into(),
        input_schema: schema::as_root(json!({"additionalProperties": false,"properties": json!({"deviceId": support::device_id_schema(),"operation": schema::constant_string("status")}),"required": [],"type": "object"})),
        annotations: support::read_only_annotations("Read device fold"),
        output_schema: Some(schema::root_object(&[("before", before_schema()),("deviceId", schema::string()),("durationMilliseconds", schema::integer_range(Some(0), None)),("generation", schema::integer_range(Some(1), None)),("metadata", common::response_metadata()),("sessionId", schema::string()),("state", before_schema())], &["deviceId","sessionId","generation","state","metadata"])),
        meta: None,
    }
}

pub(crate) fn set_fold() -> Tool {
    Tool {
        name: "set_fold".into(),
        title: "Device Fold".into(),
        description: "Moves the hinge of a foldable device (iPhone Duo, Pixel Fold). set takes exactly one of: a posture (folded 0°, unfolded 180°), a pose, or an angle (the device picks the panel). A pose is the shape of the fold, apart from how the device is held: closed 0° cover, tent 50° cover, laptop 110° inner, book 130° inner, open 180° inner; a pose the device cannot hold (get_fold supportedPoses) fails capability_unavailable reason=pose_unreachable. tent and laptop are put down landscapeLeft; every other target leaves the device held as it is. orientation holds it that way instead (open held landscapeLeft shows the iPhone Duo's inner panel tall). A posture or pose waits for its panel to light and fails timeout otherwise. A posture change is a geometry change: snapshots and refs taken before it are stale. Single-panel devices fail capability_unavailable.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("set")),("orientation", schema::enumeration(&["portrait","portraitUpsideDown","landscapeLeft","landscapeRight"])),("posture", schema::enumeration(&values::<DevicePosture>())),("sweepMilliseconds", schema::integer_range(Some(0), Some(5000)))], &["operation","posture"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("set")),("orientation", schema::enumeration(&["portrait","portraitUpsideDown","landscapeLeft","landscapeRight"])),("pose", schema::enumeration(&values::<DevicePose>())),("sweepMilliseconds", schema::integer_range(Some(0), Some(5000)))], &["operation","pose"]),schema::object(&[("angleDegrees", schema::number_range(Some(0.0), Some(180.0))),("deviceId", support::device_id_schema()),("operation", schema::constant_string("set")),("orientation", schema::enumeration(&["portrait","portraitUpsideDown","landscapeLeft","landscapeRight"])),("sweepMilliseconds", schema::integer_range(Some(0), Some(5000)))], &["operation","angleDegrees"])]),
        annotations: support::mutating_annotations("Device Fold", false, true),
        output_schema: Some(schema::root_object(&[("before", before_schema()),("deviceId", schema::string()),("durationMilliseconds", schema::integer_range(Some(0), None)),("generation", schema::integer_range(Some(1), None)),("metadata", common::response_metadata()),("sessionId", schema::string()),("state", before_schema())], &["deviceId","sessionId","generation","state","metadata"])),
        meta: None,
    }
}

fn before_schema() -> Value {
    schema::object(
        &[
            ("displayIdentifier", schema::integer_range(Some(0), None)),
            ("hingeAngleDegrees", schema::number()),
            (
                "orientation",
                schema::enumeration(&values::<DevicePhysicalOrientation>()),
            ),
            ("panelCount", schema::integer_range(Some(2), None)),
            ("pose", schema::enumeration(&values::<DevicePose>())),
            ("posture", schema::enumeration(&values::<DevicePosture>())),
            (
                "supportedPoses",
                schema::array(schema::enumeration(&values::<DevicePose>())),
            ),
        ],
        &[
            "posture",
            "displayIdentifier",
            "panelCount",
            "supportedPoses",
        ],
    )
}
