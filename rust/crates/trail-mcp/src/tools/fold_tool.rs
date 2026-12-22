//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, ToolSplit, answer, operation, refuse};
use crate::values::*;
use serde::Deserialize;
use serde_json::Value;
use serde_json::json;
use trail_api as api;
use trail_client_models::{DeviceFoldState, DeviceFoldTarget, DevicePose, DevicePosture};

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
            ("orientation", schema::enumeration(&values::<DevicePhysicalOrientation>())),
            ("panelCount", schema::integer_range(Some(2), None)),
            ("pose", schema::enumeration(&values::<DevicePose>())),
            ("posture", schema::enumeration(&values::<DevicePosture>())),
            ("supportedPoses", schema::array(schema::enumeration(&values::<DevicePose>()))),
        ],
        &["posture", "displayIdentifier", "panelCount", "supportedPoses"],
    )
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.split("get_fold", ToolSplit::of(&["status"]), run);
    handlers.split("set_fold", ToolSplit::of(&["set"]), run);
}

#[derive(Clone, Copy)]
enum Operation {
    Status,
    Set,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    device_id: Option<String>,
    posture: Option<DevicePosture>,
    pose: Option<DevicePose>,
    angle_degrees: Option<f64>,
    orientation: Option<api::DevicePhysicalOrientation>,
    sweep_milliseconds: Option<i64>,
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let (operation, keys) = operation(
        &arguments,
        &[
            ("status", Operation::Status, &["deviceId"]),
            (
                "set",
                Operation::Set,
                &["deviceId", "posture", "pose", "angleDegrees", "orientation", "sweepMilliseconds"],
            ),
        ],
        "Fold operation is invalid.",
    )?;
    let arguments: Arguments = decode(arguments, &keys)?;
    let device = context.device(arguments.device_id.as_deref())?;
    match operation {
        Operation::Status => {
            let result = context.client.device_fold(&device).await?;
            answer(
                &summary(&result.state),
                &json!({
                    "deviceId": result.device_id,
                    "sessionId": result.session_id,
                    "generation": result.generation,
                    "state": result.state,
                    "metadata": result.metadata,
                }),
            )
        }
        Operation::Set => {
            let target = match (arguments.posture, arguments.pose, arguments.angle_degrees) {
                (Some(posture), None, None) => DeviceFoldTarget::Posture(posture),
                (None, Some(pose), None) => DeviceFoldTarget::Pose(pose),
                (None, None, Some(angle)) => DeviceFoldTarget::Angle(angle),
                _ => return refuse("Fold set takes exactly one of posture, pose or angleDegrees."),
            };
            let result = context
                .client
                .change_device_fold(&device, target, arguments.orientation, arguments.sweep_milliseconds)
                .await?;
            answer(
                &summary(&result.after),
                &json!({
                    "deviceId": result.device_id,
                    "sessionId": result.session_id,
                    "generation": result.generation,
                    "state": result.after,
                    "before": result.before,
                    "durationMilliseconds": result.duration_milliseconds,
                    "metadata": result.metadata,
                }),
            )
        }
    }
}

fn summary(state: &DeviceFoldState) -> String {
    let pose = state.pose.map(|pose| format!(", pose {}", pose.as_str())).unwrap_or_default();
    let poses: Vec<&str> = state.supported_poses.iter().map(|pose| pose.as_str()).collect();
    format!("Posture {}{pose}. Poses: {}.", state.posture.as_str(), poses.join(", "))
}
