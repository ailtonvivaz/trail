//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::{self, decode};
use crate::common;
use crate::result::{ToolFailure, image};
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{
    Handlers, ToolAnswer, ToolArguments, ToolContext, ToolSplit, answer, operation, refuse, required, structured,
};
use crate::values::*;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use serde_json::json;
use trail_base::this_host;
use trail_client_models::{
    CameraFrameRect, CameraPreviewFormat, CameraPreviewOrigin, CameraPreviewResult, CameraSource, CameraSourceFit,
    CameraSourceKind, CameraSourceSelection, ResponseMetadata,
};

pub(crate) fn get_camera() -> Tool {
    Tool {
        name: "get_camera".into(),
        title: "Get camera".into(),
        description: concat!("Reads the Trail camera of one device without opening source files: describe (camera support and the current source), runtime_health, preview (the current camera frame), codes (codes the camera reads) or host_cameras (the cameras of ", this_host!(), " to use as a source). Change it with set_camera_source.").into(),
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
        description: "Sets the camera source for one app or clears it. Use get_camera describe for supported sources. Blue and red can show test QR text. Omit qr to remove the code.".into(),
        input_schema: schema::root_one_of(vec![
            schema::object(&[
                ("deviceId", support::device_id_schema()),
                ("operation", schema::constant_string("set_source")),
                ("selection",schema::object(&[
                    ("applicationId",schema::string()),
                    ("source",source_schema(false)),
                    ("qr",schema::described_string("Test text for blue or red only. Use 1 to 256 UTF-8 bytes without NUL. It may appear in captures.")),
                ], &["source","applicationId"])),
            ], &["operation","selection"]),
            schema::object(&[("deviceId",support::device_id_schema()),("operation",schema::constant_string("clear"))], &["operation"]),
        ]),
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
            &["deviceId", "sessionId", "generation", "confirmed", "runtime", "metadata"],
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
            ("activeSource", source_schema(true)),
            ("applicationId", schema::string()),
            ("captureState", schema::enumeration(&values::<CameraAppCaptureState>())),
            ("hasQrCode", schema::boolean()),
            ("diagnostic", common::safe_diagnostic()),
            ("pendingSource", source_schema(true)),
            ("processId", schema::integer()),
            ("state", schema::enumeration(&values::<CameraRuntimeState>())),
        ],
        &["state"],
    )
}

fn source_schema(output: bool) -> Value {
    let mirror = || {
        if output {
            schema::described_boolean(
                "Whether the picture is flipped horizontally. Only the kinds in describe's mirrorSources can be mirrored.",
            )
        } else {
            mirror_schema()
        }
    };
    let file = |kind: &str| {
        schema::object(
            &[
                ("fit", fit_schema()),
                ("kind", schema::constant_string(kind)),
                ("mirror", mirror()),
                (
                    "path",
                    if output {
                        schema::string()
                    } else {
                        schema::described_string("Local media path consumed by the Trail daemon; MCP does not open it.")
                    },
                ),
            ],
            if output { &["kind", "path", "fit"] } else { &["kind", "path"] },
        )
    };
    let required: &[&str] = if output { &["kind", "fit"] } else { &["kind"] };
    json!({"oneOf": [
        file("image"),file("video"),
        schema::object(&[("fit",fit_schema()),("kind",schema::constant_string("webcam")),("mirror",mirror()),("webcamId",schema::string())],required),
        schema::object(&[("kind",schema::enumeration(&["pattern","blue","red"])),("fit",schema::constant_string("contain")),("mirror",json!({"type":"boolean","const":false}))],required)
    ]})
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
            ("disposition", schema::enumeration(&["committed", "unchanged", "rolled_back", "rollback_failed"])),
            ("failure", common::safe_diagnostic()),
            ("operation", schema::enumeration(&["set_source", "clear", "restart_runtime", "release_runtime"])),
            ("previous", runtime_schema()),
            ("rollbackFailure", common::safe_diagnostic()),
        ],
        &["operation", "disposition", "previous", "current"],
    )
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.split(
        "get_camera",
        ToolSplit::of(&["describe", "runtime_health", "preview", "codes", "host_cameras"]),
        run,
    );
    handlers.split("set_camera_source", ToolSplit::of(&["set_source", "clear"]), run);
    handlers.split("reset_camera_runtime", ToolSplit::of(&["restart_runtime", "release_runtime"]), run);
    handlers.split("confirm_camera_active", ToolSplit::of(&["confirm_active"]), run);
}

#[derive(Clone, Copy, PartialEq)]
enum Operation {
    Describe,
    SetSource,
    Clear,
    RuntimeHealth,
    RestartRuntime,
    ReleaseRuntime,
    ConfirmActive,
    Preview,
    Codes,
    HostCameras,
}

const OPERATIONS: &[(&str, Operation, &[&str])] = &[
    ("describe", Operation::Describe, &["deviceId"]),
    ("set_source", Operation::SetSource, &["deviceId", "selection"]),
    ("clear", Operation::Clear, &["deviceId"]),
    ("runtime_health", Operation::RuntimeHealth, &["deviceId"]),
    ("restart_runtime", Operation::RestartRuntime, &["deviceId"]),
    ("release_runtime", Operation::ReleaseRuntime, &["deviceId"]),
    ("confirm_active", Operation::ConfirmActive, &["deviceId"]),
    ("preview", Operation::Preview, &["deviceId", "maxWidth", "format"]),
    ("codes", Operation::Codes, &["deviceId"]),
    ("host_cameras", Operation::HostCameras, &["deviceId"]),
];

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    device_id: Option<String>,
    selection: Option<SelectionArguments>,
    max_width: Option<i64>,
    format: Option<CameraPreviewFormat>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SelectionArguments {
    source: SourceArguments,
    qr: Option<String>,
    application_id: String,
}

/// Read apart from the source itself, whose limits have messages of their own.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SourceArguments {
    kind: CameraSourceKind,
    path: Option<String>,
    webcam_id: Option<String>,
    fit: Option<CameraSourceFit>,
    mirror: Option<bool>,
}

impl SelectionArguments {
    fn selection(self) -> Result<CameraSourceSelection, ToolFailure> {
        let SourceArguments { kind, path, webcam_id, fit, mirror } = self.source;
        let source = CameraSource::new(kind, path, webcam_id, fit.unwrap_or(CameraSourceFit::Contain), mirror)?;
        Ok(CameraSourceSelection::new(source, self.application_id)?.with_qr(self.qr)?)
    }
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let (operation, keys) = operation(&arguments, OPERATIONS, "Camera operation is invalid.")?;
    if operation == Operation::SetSource {
        check_selection(&arguments)?;
    }
    let arguments: Arguments = decode(arguments, &keys)?;
    let device = context.device(arguments.device_id.as_deref())?;
    let client = &context.client;
    match operation {
        Operation::Describe => {
            let result = client.describe_camera(&device).await?;
            answer(&format!("Described camera support for {}.", result.device_id), &result)
        }
        Operation::SetSource => {
            let selection = required(arguments.selection, "selection")?.selection()?;
            let result = client.set_camera_source(&device, &selection).await?;
            answer(&format!("Set the camera source for {}.", result.device_id), &result)
        }
        Operation::Clear => {
            let result = client.clear_camera(&device).await?;
            answer(&format!("Cleared the camera source for {}.", result.device_id), &result)
        }
        Operation::RuntimeHealth => {
            let result = client.camera_runtime_health(&device).await?;
            answer(&format!("Read camera runtime health for {}.", result.device_id), &result)
        }
        Operation::RestartRuntime => {
            let result = client.restart_camera_runtime(&device).await?;
            answer(&format!("Restarted the camera runtime for {}.", result.device_id), &result)
        }
        Operation::ReleaseRuntime => {
            let result = client.release_camera_runtime(&device).await?;
            answer(&format!("Released the camera runtime for {}.", result.device_id), &result)
        }
        Operation::ConfirmActive => {
            let result = client.confirm_camera_active(&device).await?;
            answer(&format!("Confirmed camera activation for {}.", result.device_id), &result)
        }
        Operation::Preview => {
            let format = arguments.format.unwrap_or(CameraPreviewFormat::Png);
            preview_answer(&client.capture_camera_preview(&device, arguments.max_width, format).await?)
        }
        Operation::Codes => {
            let result = client.read_camera_codes(&device).await?;
            answer(&format!("Read camera codes for {}.", result.device_id), &result)
        }
        Operation::HostCameras => {
            let result = client.host_cameras(&device).await?;
            let count = result.catalog.devices.len();
            answer(&format!("Found {count} Mac cameras for {}.", result.device_id), &result)
        }
    }
}

fn check_selection(arguments: &ToolArguments) -> Result<(), ToolFailure> {
    let selection = arguments::object(arguments.get("selection"), "selection", &["source", "applicationId", "qr"])?;
    let source = selection.get("source");
    let kind =
        source.and_then(|source| source.get("kind")).and_then(Value::as_str).and_then(CameraSourceKind::from_raw);
    let keys: &[&str] = match kind {
        Some(CameraSourceKind::Image | CameraSourceKind::Video) => &["kind", "fit", "mirror", "path"],
        Some(CameraSourceKind::Webcam) => &["kind", "fit", "mirror", "webcamId"],
        Some(CameraSourceKind::Pattern | CameraSourceKind::Blue | CameraSourceKind::Red) => &["kind", "fit", "mirror"],
        None => return refuse("Camera source requires a valid kind discriminator."),
    };
    arguments::object(source, "selection.source", keys)?;
    Ok(())
}

/// What the structure says of a preview: everything but its bytes, which are the image content.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct PreviewOutput<'a> {
    device_id: &'a str,
    session_id: &'a str,
    generation: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    frame: Option<PreviewFrameOutput<'a>>,
    metadata: &'a ResponseMetadata,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct PreviewFrameOutput<'a> {
    format: CameraPreviewFormat,
    width: i64,
    height: i64,
    origin: &'a CameraPreviewOrigin,
    safe_area: &'a CameraFrameRect,
}

fn preview_answer(result: &CameraPreviewResult) -> ToolAnswer {
    let device = &result.device_id;
    let output = PreviewOutput {
        device_id: device,
        session_id: &result.session_id,
        generation: result.generation,
        frame: result.frame.as_ref().map(|frame| PreviewFrameOutput {
            format: frame.format,
            width: frame.width,
            height: frame.height,
            origin: &frame.origin,
            safe_area: &frame.safe_area,
        }),
        metadata: &result.metadata,
    };
    let Some(frame) = &result.frame else {
        return answer(&format!("No camera preview frame is available for {device}."), &output);
    };
    let mime_type = match frame.format {
        CameraPreviewFormat::Png => "image/png",
        CameraPreviewFormat::Jpeg => "image/jpeg",
    };
    image(
        &format!("Captured a camera preview from {device}."),
        &frame.data,
        mime_type,
        structured(&output)?,
        Vec::new(),
    )
}
