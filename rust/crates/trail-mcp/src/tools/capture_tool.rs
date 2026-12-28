//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::common;
use crate::result::{self, ToolFailure};
use crate::schema;
use crate::state_resources;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, ToolSplit, refuse, structured};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use serde_json::json;
use std::path::Path;
use trail_api as api;
use trail_client_models::{
    Capture, CaptureAspect, CaptureCodec, CaptureExport, CaptureExportOptions, CaptureKind, CapturePauses,
    CapturePhase, CaptureReference, CaptureResult, CaptureSoundAdviceSurface, ResponseMetadata,
};
use trail_logging::{Area, LogValue, Logger};

pub(crate) fn list_captures() -> Tool {
    Tool {
        name: "list_captures".into(),
        title: "List Captures".into(),
        description: "Lists the Captures in the gallery the desktop shows, newest first. Filter by deviceId or kind (image, video). Read one with get_capture.".into(),
        input_schema: schema::as_root(json!({"additionalProperties": false,"properties": json!({"action": schema::constant_string("list"),"deviceId": support::device_id_schema(),"kind": schema::described_enumeration("list: only images or only videos.", &["image","video"])}),"required": [],"type": "object"})),
        annotations: support::read_only_annotations("List Captures"),
        output_schema: Some(schema::root_object(&[("captures", captures_schema()),("deleted", schema::array(schema::string())),("export", result_schema()),("imported", schema::boolean()),("metadata", common::response_metadata()),("notes", schema::array(schema::string()))], &["captures","metadata"])),
        meta: None,
    }
}

pub(crate) fn get_capture() -> Tool {
    Tool {
        name: "get_capture".into(),
        title: "Get a Capture".into(),
        description: "Reads a Capture by captureId or absolute .trailcapture path. Shows audio gaps and recent exports with their IDs, progress and completed files. Find Capture IDs with list_captures.".into(),
        input_schema: schema::as_root(json!({"additionalProperties": false,"properties": json!({"action": schema::constant_string("show"),"captureId": schema::described_string("The Capture to stop, show, export or delete."),"deviceId": support::device_id_schema(),"path": schema::described_string("show, export, import: an absolute path to a .trailcapture package.")}),"required": [],"type": "object"})),
        annotations: support::read_only_annotations("Get a Capture"),
        output_schema: Some(schema::root_object(&[("captures", captures_schema()),("deleted", schema::array(schema::string())),("export", result_schema()),("imported", schema::boolean()),("metadata", common::response_metadata()),("notes", schema::array(schema::string()))], &["captures","metadata"])),
        meta: None,
    }
}

pub(crate) fn capture_screen() -> Tool {
    Tool {
        name: "capture_screen".into(),
        title: "Capture the screen".into(),
        description: "Keeps the screen in the gallery. Action `image` captures it and returns it; `start_video` records it until `stop_video` (by captureId; one video per device, it keeps recording across calls); `deviceSound` true or false overrides, for this video, whether it records the device's sound (see get_capture_settings). To only look at the screen without saving, use take_screenshot.".into(),
        input_schema: schema::root_object(&[("action", schema::enumeration(&["image","start_video","stop_video"])),("applicationId", schema::described_string("image, start_video: the app the Capture is of, when you know it (else the focused one).")),("captureId", schema::described_string("The Capture to stop, show, export or delete.")),("deviceId", support::device_id_schema()),("deviceSound", schema::described_boolean("Override sound for this video. Otherwise the instance preference or Capture settings apply. Check start_video.deviceSound on an app instance."))], &["action"]),
        annotations: support::mutating_annotations("Capture the screen", false, false),
        output_schema: Some(schema::root_object(&[("captures", captures_schema()),("deleted", schema::array(schema::string())),("export", result_schema()),("imported", schema::boolean()),("metadata", common::response_metadata()),("notes", schema::array(schema::string()))], &["captures","metadata"])),
        meta: None,
    }
}

pub(crate) fn transfer_capture() -> Tool {
    Tool {
        name: "transfer_capture".into(),
        title: "Import or export a Capture".into(),
        description: "`import` copies the package at `path` into the gallery, keeping its id (`imported` false when it was already there); `export` writes a Capture (by captureId or `path`) as PNG (image) or MP4 (video) and returns its file: `framed` (default true) puts the device's frame around the screen (a foldable always shows its 3D model) on `background` (#RRGGBB, or none for an image), in `aspect` (square, portrait, fourByFive, landscape), with a video's `touches` (default true) in `touchColor`, encoded with `codec` (hevc or h264), with the screen reader's speech drawn and as subtitles (`captions`, default true), a video's still, silent stretches of 2 s or more skipped unless `pauses` is keep (0.5 s kept at each end, sound never cut); unframed is the screen upright as drawn (not for a foldable's video).".into(),
        input_schema: schema::root_object(&[("action", schema::enumeration(&["import","export"])),("aspect", schema::enumeration(&["square","portrait","fourByFive","landscape"])),("background", schema::described_string("#RRGGBB, or none (images only).")),("captions", schema::boolean()),("captureId", schema::described_string("The Capture to stop, show, export or delete.")),("codec", schema::enumeration(&["hevc","h264"])),("deviceId", support::device_id_schema()),("framed", schema::boolean()),("path", schema::described_string("show, export, import: an absolute path to a .trailcapture package.")),("pauses", schema::enumeration(&["skip","keep"])),("touchColor", schema::described_string("#RRGGBB.")),("touches", schema::boolean())], &["action"]),
        annotations: support::mutating_annotations("Import or export a Capture", false, false),
        output_schema: Some(schema::root_object(&[("captures", captures_schema()),("deleted", schema::array(schema::string())),("export", result_schema()),("imported", schema::boolean()),("metadata", common::response_metadata()),("notes", schema::array(schema::string()))], &["captures","metadata"])),
        meta: None,
    }
}

pub(crate) fn delete_capture() -> Tool {
    Tool {
        name: "delete_capture".into(),
        title: "Delete Captures".into(),
        description: "Deletes Captures (captureIds) from the gallery the desktop shows. A deleted Capture does not come back: delete only what the user asked to remove.".into(),
        input_schema: schema::as_root(json!({"additionalProperties": false,"properties": json!({"action": schema::constant_string("delete"),"captureIds": schema::bounded_array(schema::string(), 1000),"deviceId": support::device_id_schema()}),"required": [],"type": "object"})),
        annotations: support::mutating_annotations("Delete Captures", true, true),
        output_schema: Some(schema::root_object(&[("captures", captures_schema()),("deleted", schema::array(schema::string())),("export", result_schema()),("imported", schema::boolean()),("metadata", common::response_metadata()),("notes", schema::array(schema::string()))], &["captures","metadata"])),
        meta: None,
    }
}

fn captures_schema() -> Value {
    schema::array(schema::object(
        &[
            ("applicationId", schema::string()),
            ("applicationName", schema::string()),
            ("applicationVersion", schema::string()),
            ("captureId", schema::string()),
            ("createdAt", schema::string()),
            ("deviceId", schema::string()),
            ("deviceName", schema::string()),
            ("deviceOs", schema::string()),
            (
                "exports",
                schema::array(schema::object(
                    &[
                        ("exportId", schema::string()),
                        (
                            "phase",
                            schema::enumeration(&["rendering", "completed", "failed", "interrupted", "unavailable"]),
                        ),
                        ("progress", schema::integer_range(Some(0), Some(100))),
                        ("result", result_schema()),
                        ("startedAt", schema::string()),
                    ],
                    &["exportId", "phase", "startedAt"],
                )),
            ),
            ("foldable", schema::boolean()),
            ("formatVersion", schema::integer_range(Some(1), None)),
            (
                "frame",
                schema::object(
                    &[
                        ("contentRotation", schema::integer_range(Some(0), None)),
                        ("cornerRadii", schema::array(schema::number_range(Some(0.0), None))),
                        (
                            "layers",
                            schema::array(schema::object(
                                &[
                                    ("destination", common::screen_rect()),
                                    ("file", schema::string()),
                                    ("maskPolarity", schema::string()),
                                    ("role", schema::string()),
                                    ("source", common::screen_rect()),
                                ],
                                &["role", "file", "source", "destination"],
                            )),
                        ),
                        ("screenRect", common::screen_rect()),
                        (
                            "size",
                            schema::object(
                                &[
                                    ("height", schema::integer_range(Some(1), None)),
                                    ("width", schema::integer_range(Some(1), None)),
                                ],
                                &["width", "height"],
                            ),
                        ),
                    ],
                    &["size", "screenRect", "cornerRadii", "contentRotation", "layers"],
                ),
            ),
            ("hardwareModel", schema::string()),
            (
                "image",
                schema::object(
                    &[
                        ("file", schema::string()),
                        ("geometry", common::screen_geometry()),
                        ("height", schema::integer_range(Some(1), None)),
                        ("hingeAngleDegrees", schema::number()),
                        (
                            "view",
                            schema::object(
                                &[
                                    ("ageMilliseconds", schema::integer_range(Some(0), None)),
                                    ("foldTurnShare", schema::number_range(Some(0.0), Some(1.0))),
                                    ("hingeAngleDegrees", schema::number_range(Some(0.0), Some(180.0))),
                                    ("rotation", schema::array(schema::number())),
                                ],
                                &["hingeAngleDegrees", "rotation", "foldTurnShare"],
                            ),
                        ),
                        ("width", schema::integer_range(Some(1), None)),
                    ],
                    &["file", "width", "height", "geometry"],
                ),
            ),
            ("kind", schema::enumeration(&["image", "video"])),
            ("name", schema::string()),
            ("path", schema::string()),
            ("phase", schema::enumeration(&["recording", "ready", "interrupted"])),
            ("preview", schema::string()),
            ("previewLook", schema::string()),
            ("thumbnail", schema::string()),
            ("title", schema::string()),
            (
                "video",
                schema::object(
                    &[
                        (
                            "captions",
                            schema::array(schema::object(
                                &[
                                    ("endMilliseconds", schema::integer_range(Some(0), None)),
                                    ("startMilliseconds", schema::integer_range(Some(0), None)),
                                    ("text", schema::string()),
                                    ("wholeEndMilliseconds", schema::integer_range(Some(0), None)),
                                ],
                                &["text", "startMilliseconds", "endMilliseconds"],
                            )),
                        ),
                        ("durationMilliseconds", schema::integer_range(Some(0), None)),
                        ("endedAt", schema::string()),
                        (
                            "interruptions",
                            schema::array(schema::object(
                                &[
                                    ("code", schema::string()),
                                    ("durationMilliseconds", schema::integer_range(Some(0), None)),
                                    ("startMilliseconds", schema::integer_range(Some(0), None)),
                                ],
                                &["startMilliseconds", "code"],
                            )),
                        ),
                        (
                            "segments",
                            schema::array(schema::object(
                                &[
                                    ("byteCount", schema::integer_range(Some(0), None)),
                                    ("codec", schema::string()),
                                    ("file", schema::string()),
                                    ("frames", schema::integer_range(Some(0), None)),
                                    ("height", schema::integer_range(Some(1), None)),
                                    ("panel", schema::string()),
                                    ("skippedFrames", schema::integer_range(Some(0), None)),
                                    ("startMilliseconds", schema::integer_range(Some(0), None)),
                                    ("width", schema::integer_range(Some(1), None)),
                                ],
                                &[
                                    "panel",
                                    "file",
                                    "width",
                                    "height",
                                    "codec",
                                    "startMilliseconds",
                                    "frames",
                                    "skippedFrames",
                                    "byteCount",
                                ],
                            )),
                        ),
                        (
                            "sound",
                            schema::object(
                                &[
                                    (
                                        "reason",
                                        schema::enumeration(&[
                                            "ios_26_or_earlier",
                                            "permission_denied",
                                            "sound_setting_off",
                                            "android_12_or_earlier",
                                            "capture_failed",
                                        ]),
                                    ),
                                    ("state", schema::enumeration(&["recorded", "off", "unavailable"])),
                                    (
                                        "track",
                                        schema::object(
                                            &[
                                                ("byteCount", schema::integer_range(Some(0), None)),
                                                ("channels", schema::integer_range(Some(1), None)),
                                                ("codec", schema::string()),
                                                ("durationMilliseconds", schema::integer_range(Some(0), None)),
                                                ("file", schema::string()),
                                                (
                                                    "gaps",
                                                    schema::array(schema::object(
                                                        &[
                                                            (
                                                                "durationMilliseconds",
                                                                schema::integer_range(Some(1), None),
                                                            ),
                                                            ("startMilliseconds", schema::integer_range(Some(0), None)),
                                                        ],
                                                        &["startMilliseconds", "durationMilliseconds"],
                                                    )),
                                                ),
                                                ("gapsTruncated", schema::boolean()),
                                                ("sampleRate", schema::integer_range(Some(1), None)),
                                                ("startMilliseconds", schema::integer_range(Some(0), None)),
                                            ],
                                            &[
                                                "file",
                                                "startMilliseconds",
                                                "codec",
                                                "sampleRate",
                                                "channels",
                                                "byteCount",
                                                "durationMilliseconds",
                                            ],
                                        ),
                                    ),
                                ],
                                &["state"],
                            ),
                        ),
                        (
                            "stillStretches",
                            schema::array(schema::object(
                                &[
                                    ("durationMilliseconds", schema::integer_range(Some(0), None)),
                                    ("startMilliseconds", schema::integer_range(Some(0), None)),
                                ],
                                &["startMilliseconds", "durationMilliseconds"],
                            )),
                        ),
                        ("timeline", schema::string()),
                    ],
                    &["timeline", "segments", "sound"],
                ),
            ),
            ("writerVersion", schema::string()),
        ],
        &["captureId", "kind", "name", "formatVersion", "phase", "createdAt", "path", "foldable"],
    ))
}

fn result_schema() -> Value {
    schema::object(
        &[
            ("byteCount", schema::integer_range(Some(0), None)),
            ("captions", schema::boolean()),
            ("captureId", schema::string()),
            ("codec", schema::enumeration(&["hevc", "h264"])),
            ("durationMilliseconds", schema::integer_range(Some(0), None)),
            ("exportId", schema::string()),
            ("frames", schema::integer_range(Some(0), None)),
            ("height", schema::integer_range(Some(1), None)),
            ("kind", schema::enumeration(&["image", "video"])),
            ("path", schema::string()),
            ("width", schema::integer_range(Some(1), None)),
        ],
        &["captureId", "kind", "path", "width", "height", "byteCount"],
    )
}

static LOG: Logger = Logger::new(Area::Mcp, "capture");

pub(super) fn bind(handlers: &mut Handlers) {
    let list = ToolSplit::of(&["list"]).without(&[
        "applicationId",
        "deviceSound",
        "captureId",
        "captureIds",
        "path",
        "framed",
        "background",
        "aspect",
        "touches",
        "touchColor",
        "codec",
        "captions",
        "pauses",
    ]);
    let show = ToolSplit::of(&["show"]).without(&[
        "applicationId",
        "deviceSound",
        "captureIds",
        "kind",
        "framed",
        "background",
        "aspect",
        "touches",
        "touchColor",
        "codec",
        "captions",
        "pauses",
    ]);
    let take = ToolSplit::of(&["image", "start_video", "stop_video"]).without(&[
        "captureIds",
        "kind",
        "path",
        "framed",
        "background",
        "aspect",
        "touches",
        "touchColor",
        "codec",
        "captions",
        "pauses",
    ]);
    let transfer =
        ToolSplit::of(&["import", "export"]).without(&["applicationId", "deviceSound", "captureIds", "kind"]);
    let delete = ToolSplit::of(&["delete"]).without(&[
        "applicationId",
        "deviceSound",
        "captureId",
        "path",
        "kind",
        "framed",
        "background",
        "aspect",
        "touches",
        "touchColor",
        "codec",
        "captions",
        "pauses",
    ]);
    handlers.split("list_captures", list.by("action"), run);
    handlers.split("get_capture", show.by("action"), run);
    handlers.split("capture_screen", take.by("action"), run);
    handlers.split("transfer_capture", transfer.by("action"), run);
    handlers.split("delete_capture", delete.by("action"), run);
}

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Action {
    Image,
    StartVideo,
    StopVideo,
    List,
    Show,
    Import,
    Export,
    Delete,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    action: Action,
    device_id: Option<String>,
    application_id: Option<String>,
    device_sound: Option<bool>,
    capture_id: Option<String>,
    capture_ids: Option<Vec<String>>,
    path: Option<String>,
    kind: Option<api::CaptureKind>,
    framed: Option<bool>,
    background: Option<String>,
    aspect: Option<CaptureAspect>,
    touches: Option<bool>,
    touch_color: Option<String>,
    codec: Option<CaptureCodec>,
    captions: Option<bool>,
    pauses: Option<CapturePauses>,
}

#[derive(Serialize)]
struct Output<'a> {
    captures: &'a [Capture],
    #[serde(skip_serializing_if = "Option::is_none")]
    export: Option<&'a CaptureExport>,
    #[serde(skip_serializing_if = "Option::is_none")]
    deleted: Option<&'a [String]>,
    #[serde(skip_serializing_if = "Option::is_none")]
    imported: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    notes: Option<Vec<String>>,
    metadata: &'a ResponseMetadata,
}

impl<'a> Output<'a> {
    fn new(captures: &'a [Capture], metadata: &'a ResponseMetadata) -> Self {
        Self { captures, export: None, deleted: None, imported: None, notes: None, metadata }
    }

    /// The structure, and a link to the Capture when the answer is about one.
    fn told(&self, text: &str) -> ToolAnswer {
        let links = match self.captures {
            [capture] => vec![state_resources::link(&structured(capture)?)?],
            _ => Vec::new(),
        };
        result::success(text, structured(self)?, links)
    }
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: Arguments = decode(
        arguments,
        &[
            "action",
            "deviceId",
            "applicationId",
            "deviceSound",
            "captureId",
            "captureIds",
            "path",
            "kind",
            "framed",
            "background",
            "aspect",
            "touches",
            "touchColor",
            "codec",
            "captions",
            "pauses",
        ],
    )?;
    let client = &context.client;
    match arguments.action {
        Action::Image => take_image(&context, &arguments).await,
        Action::StartVideo => {
            let device = context.device(arguments.device_id.as_deref())?;
            let application = arguments.application_id.as_deref();
            let result =
                client.start_capture(&device, api::CaptureKind::Video, application, arguments.device_sound).await?;
            told_video(format!("Recording {}.", result.capture.capture_id), &result)
        }
        Action::StopVideo => {
            let Some(id) = arguments.capture_id.as_ref().filter(|id| !id.is_empty()) else {
                return refuse("Missing required argument: captureId.");
            };
            let result = client.stop_capture(id).await?;
            let capture = &result.capture;
            told_video(format!("{}{}{}", stopped(capture), sound(capture), interruptions(capture)), &result)
        }
        Action::List => {
            let mut result = client.list_captures(arguments.device_id.as_deref(), arguments.kind).await?;
            for capture in &mut result.captures {
                capture.exports = None;
            }
            let text = format!("{} Capture(s).", result.captures.len());
            Output::new(&result.captures, &result.metadata).told(&text)
        }
        Action::Show => {
            let result = client.read_capture(&reference(&arguments)?).await?;
            let capture = &result.capture;
            let mut text = format!("{} at {}.{}", capture.capture_id, capture.path, sound(capture));
            for export in capture.exports.iter().flatten().take(3) {
                text += &format!(" {}", export.summary());
            }
            Output::new(std::slice::from_ref(capture), &result.metadata).told(&text)
        }
        Action::Import => {
            let Some(path) = arguments.path.as_ref().filter(|path| !path.is_empty()) else {
                return refuse("Missing required argument: path.");
            };
            let result = client.import_capture(path).await?;
            let id = &result.capture.capture_id;
            let text = if result.imported {
                format!("Imported {id} into the gallery.")
            } else {
                format!("The gallery already holds {id}; nothing copied.")
            };
            let output = Output::new(std::slice::from_ref(&result.capture), &result.metadata);
            Output { imported: Some(result.imported), ..output }.told(&text)
        }
        Action::Export => export(&context, arguments).await,
        Action::Delete => {
            let ids = arguments.capture_ids.or_else(|| arguments.capture_id.map(|id| vec![id])).unwrap_or_default();
            if ids.is_empty() {
                return refuse("Missing required argument: captureIds.");
            }
            let result = client.delete_captures(&ids).await?;
            let text = format!("Deleted {} Capture(s).", result.deleted.len());
            Output { deleted: Some(&result.deleted), ..Output::new(&[], &result.metadata) }.told(&text)
        }
    }
}

async fn take_image(context: &ToolContext, arguments: &Arguments) -> ToolAnswer {
    let device = context.device(arguments.device_id.as_deref())?;
    let application = arguments.application_id.as_deref();
    let result = context.client.start_capture(&device, api::CaptureKind::Image, application, None).await?;
    let capture = &result.capture;
    let output = Output::new(std::slice::from_ref(capture), &result.metadata);
    let text = format!("Captured {} at {}.", capture.capture_id, capture.path);
    let picture = match &capture.image {
        Some(image) => read_file(&capture.url(&image.file)).await,
        None => None,
    };
    match picture {
        Some(png) => {
            let link = state_resources::link(&structured(capture)?)?;
            result::image(&text, &png, "image/png", structured(&output)?, vec![link])
        }
        None => output.told(&text),
    }
}

async fn export(context: &ToolContext, arguments: Arguments) -> ToolAnswer {
    let reference = reference(&arguments)?;
    let options = CaptureExportOptions {
        framed: arguments.framed,
        background: arguments.background,
        aspect: arguments.aspect,
        touches: arguments.touches,
        touch_color: arguments.touch_color,
        codec: arguments.codec,
        captions: arguments.captions,
        pauses: arguments.pauses,
        ..CaptureExportOptions::default()
    };
    let result = context.client.export_capture(&reference, options.clone()).await?;
    let export = &result.export;
    let mut text = format!("Exported {} to {}.", export.capture_id, export.path);
    if let Some(id) = &export.export_id {
        text += &format!(" Export {id} completed.");
    }
    if export.captions == Some(true) {
        text += " It shows the screen reader's speech drawn and as subtitles.";
    }
    let note = match context.client.read_capture(&reference).await {
        Ok(read) => read.capture.unframed_note(&options),
        Err(error) => {
            // The file is written; only whether it has a frame stays unsaid.
            LOG.debug("Exported capture not read", &[("error", LogValue::private(error))]);
            None
        }
    };
    if let Some(note) = note {
        text += &format!(" {note}");
    }
    let notes = note.map(|note| vec![note.to_owned()]);
    let output = Output { export: Some(export), notes, ..Output::new(&[], &result.metadata) };
    let picture = if export.kind == CaptureKind::Image { read_file(Path::new(&export.path)).await } else { None };
    match picture {
        Some(png) => result::image(&text, &png, "image/png", structured(&output)?, Vec::new()),
        None => output.told(&text),
    }
}

/// The answer to starting or stopping a video, with what it says about the device's sound.
fn told_video(text: String, result: &CaptureResult) -> ToolAnswer {
    let notes: Option<Vec<String>> = result
        .sound_advice
        .as_ref()
        .map(|advice| advice.iter().map(|advice| advice.text(CaptureSoundAdviceSurface::Mcp)).collect());
    let mut lines = vec![text];
    lines.extend(notes.iter().flatten().cloned());
    let output = Output::new(std::slice::from_ref(&result.capture), &result.metadata);
    Output { notes, ..output }.told(&lines.join(" "))
}

async fn read_file(file: &Path) -> Option<Vec<u8>> {
    match tokio::fs::read(file).await {
        Ok(data) => Some(data),
        Err(error) => {
            LOG.debug(
                "Capture image not attached",
                &[("path", LogValue::private(file.display())), ("error", LogValue::private(&error))],
            );
            None
        }
    }
}

fn stopped(capture: &Capture) -> String {
    let Capture { capture_id, path, .. } = capture;
    if capture.phase == CapturePhase::Interrupted {
        format!("{capture_id} ended before it was stopped; what it recorded is at {path}.")
    } else {
        format!("Stopped {capture_id} at {path}.")
    }
}

fn sound(capture: &Capture) -> String {
    capture.video.as_ref().map(|video| format!(" Sound: {}.", video.sound.summary())).unwrap_or_default()
}

fn interruptions(capture: &Capture) -> String {
    let interruptions = capture.video.as_ref().and_then(|video| video.interruptions.as_deref()).unwrap_or_default();
    if interruptions.is_empty() {
        return String::new();
    }
    let summaries: Vec<String> = interruptions.iter().map(|interruption| interruption.summary()).collect();
    format!(" Interrupted: {}.", summaries.join("; "))
}

fn reference(arguments: &Arguments) -> Result<CaptureReference, ToolFailure> {
    match (&arguments.capture_id, &arguments.path) {
        (Some(id), None) => Ok(CaptureReference::Id(id.clone())),
        (None, Some(path)) => Ok(CaptureReference::Path(path.clone())),
        _ => refuse("Give exactly one of captureId and path."),
    }
}
