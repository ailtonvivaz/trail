//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::values::*;
use serde_json::Value;
use serde_json::json;

pub(crate) fn get_camera() -> Tool {
    Tool {
        name: "get_camera".into(),
        title: "Get camera".into(),
        description: "Reads the Trail camera of one device without opening source files: describe (camera support and the current source), runtime_health, preview (the current camera frame), codes (codes the camera reads) or host_cameras (the cameras of this Mac to use as a source). Change it with set_camera_source.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("describe"))], &["operation"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("runtime_health"))], &["operation"]),schema::object(&[("deviceId", support::device_id_schema()),("format", schema::enumeration(&values::<CameraPreviewFormat>())),("maxWidth", schema::integer_range(Some(1), None)),("operation", schema::constant_string("preview"))], &["operation"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("codes"))], &["operation"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("host_cameras"))], &["operation"])]),
        annotations: support::read_only_annotations("Get camera"),
        output_schema: Some(schema::root_any_of(vec![schema::object(&[("description", schema::object(&[("appliesOn", schema::enumeration(&["immediate"])),("coldBootPolicy", schema::enumeration(&["unsupported"])),("fitSources", schema::array(schema::enumeration(&values::<CameraSourceKind>()))),("frame", schema::object(&[("height", schema::integer()),("safeArea", safe_area_schema()),("source", schema::enumeration(&["trail-canonical","platform-dictated"])),("width", schema::integer())], &["width","height","source"])),("mirrorSources", schema::array(schema::enumeration(&values::<CameraSourceKind>()))),("previewOrigin", schema::enumeration(&["device-frame"])),("requiresColdBoot", schema::array(schema::enumeration(&values::<CameraSourceKind>()))),("runtime", runtime_schema()),("supportedSources", schema::array(schema::enumeration(&values::<CameraSourceKind>()))),("surfaces", schema::array(schema::object(&[("id", schema::string()),("note", schema::string()),("supported", schema::boolean())], &["id","supported"]))),("warnings", common::diagnostics())], &["supportedSources","requiresColdBoot","coldBootPolicy","appliesOn","surfaces","runtime","warnings"])),("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("sessionId", schema::string())], &["deviceId","sessionId","generation","description","metadata"]),schema::object(&[("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("healthy", schema::boolean()),("metadata", common::response_metadata()),("runtime", runtime_schema()),("sessionId", schema::string())], &["deviceId","sessionId","generation","healthy","runtime","metadata"]),schema::object(&[("deviceId", schema::string()),("frame", schema::object(&[("format", schema::enumeration(&values::<CameraPreviewFormat>())),("height", schema::integer()),("origin", schema::enumeration(&["device-frame"])),("safeArea", safe_area_schema()),("width", schema::integer())], &["format","width","height","origin","safeArea"])),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("sessionId", schema::string())], &["deviceId","sessionId","generation","metadata"]),schema::object(&[("codes", schema::array(schema::object(&[("payload", schema::string()),("symbology", schema::enumeration(&["qr"]))], &["payload","symbology"]))),("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("sessionId", schema::string())], &["deviceId","sessionId","generation","metadata"]),schema::object(&[("catalog", schema::object(&[("authorization", schema::enumeration(&values::<HostCameraAuthorizationState>())),("devices", schema::array(schema::object(&[("diagnostics", common::diagnostics()),("id", schema::string()),("isDefault", schema::boolean()),("kind", schema::enumeration(&values::<HostCameraKind>())),("name", schema::string()),("selected", schema::boolean()),("supported", schema::boolean())], &["id","name","kind","supported","diagnostics"]))),("diagnostics", common::diagnostics())], &["authorization","devices","diagnostics"])),("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("sessionId", schema::string())], &["deviceId","sessionId","generation","catalog","metadata"])])),
        meta: None,
    }
}

pub(crate) fn set_camera_source() -> Tool {
    Tool {
        name: "set_camera_source".into(),
        title: "Set camera source".into(),
        description: "Picks what the device's camera shows: set_source chooses the source (selection.source.mirror flips it horizontally, on by default for a webcam, off for an image or video); clear removes it. Read it with get_camera.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("set_source")),("selection", schema::object(&[("applicationId", schema::string()),("source", json!({"oneOf": [schema::object(&[("fit", fit_schema()),("kind", schema::constant_string("image")),("mirror", mirror_schema()),("path", schema::described_string("Local media path consumed by the Trail daemon; MCP does not open it."))], &["kind","path"]),schema::object(&[("fit", fit_schema()),("kind", schema::constant_string("video")),("mirror", mirror_schema()),("path", schema::described_string("Local media path consumed by the Trail daemon; MCP does not open it."))], &["kind","path"]),schema::object(&[("fit", fit_schema()),("kind", schema::constant_string("webcam")),("mirror", mirror_schema()),("webcamId", schema::string())], &["kind"])]}))], &["source","applicationId"]))], &["operation","selection"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("clear"))], &["operation"])]),
        annotations: support::mutating_annotations("Set camera source", false, false),
        output_schema: Some(schema::root_object(&[("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("report", report_schema()),("sessionId", schema::string())], &["deviceId","sessionId","generation","report","metadata"])),
        meta: None,
    }
}

pub(crate) fn reset_camera_runtime() -> Tool {
    Tool {
        name: "reset_camera_runtime".into(),
        title: "Reset camera runtime".into(),
        description: "Restarts or releases the camera runtime of one device (restart_runtime, release_runtime); the app's camera drops its frames meanwhile. Use when get_camera reports an unhealthy runtime.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("restart_runtime"))], &["operation"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("release_runtime"))], &["operation"])]),
        annotations: support::mutating_annotations("Reset camera runtime", true, false),
        output_schema: Some(schema::root_object(&[("deviceId", schema::string()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("report", report_schema()),("sessionId", schema::string())], &["deviceId","sessionId","generation","report","metadata"])),
        meta: None,
    }
}

pub(crate) fn confirm_camera_active() -> Tool {
    Tool {
        name: "confirm_camera_active".into(),
        title: "Confirm camera active".into(),
        description: "Confirms the camera of one device is active, after the app opened it.".into(),
        input_schema: schema::as_root(
            json!({"additionalProperties": false,"properties": json!({"deviceId": support::device_id_schema(),"operation": schema::constant_string("confirm_active")}),"required": [],"type": "object"}),
        ),
        annotations: support::mutating_annotations("Confirm camera active", false, false),
        output_schema: Some(schema::root_object(
            &[
                ("confirmed", schema::boolean()),
                ("deviceId", schema::string()),
                ("generation", schema::integer_range(Some(0), None)),
                ("metadata", common::response_metadata()),
                ("runtime", runtime_schema()),
                ("sessionId", schema::string()),
            ],
            &[
                "deviceId",
                "sessionId",
                "generation",
                "confirmed",
                "runtime",
                "metadata",
            ],
        )),
        meta: None,
    }
}

fn safe_area_schema() -> Value {
    schema::object(
        &[
            ("height", schema::integer()),
            ("width", schema::integer()),
            ("x", schema::integer()),
            ("y", schema::integer()),
        ],
        &["x", "y", "width", "height"],
    )
}

fn runtime_schema() -> Value {
    schema::object(
        &[
            ("activeSource", active_source_schema()),
            ("applicationId", schema::string()),
            (
                "captureState",
                schema::enumeration(&values::<CameraAppCaptureState>()),
            ),
            ("diagnostic", common::safe_diagnostic()),
            ("pendingSource", active_source_schema()),
            ("processId", schema::integer()),
            (
                "state",
                schema::enumeration(&values::<CameraRuntimeState>()),
            ),
        ],
        &["state"],
    )
}

fn active_source_schema() -> Value {
    json!({"oneOf": [schema::object(&[("fit", fit_schema()),("kind", schema::constant_string("image")),("mirror", schema::described_boolean("Whether the picture is flipped horizontally. Only the kinds in describe's mirrorSources can be mirrored.")),("path", schema::string())], &["kind","path","fit"]),schema::object(&[("fit", fit_schema()),("kind", schema::constant_string("video")),("mirror", schema::described_boolean("Whether the picture is flipped horizontally. Only the kinds in describe's mirrorSources can be mirrored.")),("path", schema::string())], &["kind","path","fit"]),schema::object(&[("fit", fit_schema()),("kind", schema::constant_string("webcam")),("mirror", schema::described_boolean("Whether the picture is flipped horizontally. Only the kinds in describe's mirrorSources can be mirrored.")),("webcamId", schema::string())], &["kind","fit"])]})
}

fn fit_schema() -> Value {
    schema::described_enumeration(
        "contain or cover. Changes what the app sees only for the kinds in describe's fitSources; another kind reports the fit the platform gives it.",
        &values::<CameraSourceFit>(),
    )
}

fn mirror_schema() -> Value {
    schema::described_boolean(
        "Flips the picture horizontally, like a selfie camera. Defaults to true for a webcam and false for an image or video. Changes what the app sees only for the kinds in describe's mirrorSources; another kind reports mirror false.",
    )
}

fn report_schema() -> Value {
    schema::object(
        &[
            ("current", runtime_schema()),
            (
                "disposition",
                schema::enumeration(&["committed", "unchanged", "rolled_back", "rollback_failed"]),
            ),
            ("failure", common::safe_diagnostic()),
            (
                "operation",
                schema::enumeration(&["set_source", "clear", "restart_runtime", "release_runtime"]),
            ),
            ("previous", runtime_schema()),
            ("rollbackFailure", common::safe_diagnostic()),
        ],
        &["operation", "disposition", "previous", "current"],
    )
}
