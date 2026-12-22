//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use serde_json::Value;
use serde_json::json;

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
        input_schema: schema::root_object(&[("action", schema::enumeration(&["image","start_video","stop_video"])),("applicationId", schema::described_string("image, start_video: the app the Capture is of, when you know it (else the focused one).")),("captureId", schema::described_string("The Capture to stop, show, export or delete.")),("deviceId", support::device_id_schema()),("deviceSound", schema::described_boolean("start_video: record the device's sound for this video (true) or not (false); absent follows set_capture_settings."))], &["action"]),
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
                            schema::enumeration(&[
                                "rendering",
                                "completed",
                                "failed",
                                "interrupted",
                                "unavailable",
                            ]),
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
                        (
                            "cornerRadii",
                            schema::array(schema::number_range(Some(0.0), None)),
                        ),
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
                    &[
                        "size",
                        "screenRect",
                        "cornerRadii",
                        "contentRotation",
                        "layers",
                    ],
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
                                    (
                                        "hingeAngleDegrees",
                                        schema::number_range(Some(0.0), Some(180.0)),
                                    ),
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
            (
                "phase",
                schema::enumeration(&["recording", "ready", "interrupted"]),
            ),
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
                                    (
                                        "state",
                                        schema::enumeration(&["recorded", "off", "unavailable"]),
                                    ),
                                    (
                                        "track",
                                        schema::object(
                                            &[
                                                ("byteCount", schema::integer_range(Some(0), None)),
                                                ("channels", schema::integer_range(Some(1), None)),
                                                ("codec", schema::string()),
                                                (
                                                    "durationMilliseconds",
                                                    schema::integer_range(Some(0), None),
                                                ),
                                                ("file", schema::string()),
                                                (
                                                    "gaps",
                                                    schema::array(schema::object(
                                                        &[
                                                            (
                                                                "durationMilliseconds",
                                                                schema::integer_range(
                                                                    Some(1),
                                                                    None,
                                                                ),
                                                            ),
                                                            (
                                                                "startMilliseconds",
                                                                schema::integer_range(
                                                                    Some(0),
                                                                    None,
                                                                ),
                                                            ),
                                                        ],
                                                        &[
                                                            "startMilliseconds",
                                                            "durationMilliseconds",
                                                        ],
                                                    )),
                                                ),
                                                ("gapsTruncated", schema::boolean()),
                                                (
                                                    "sampleRate",
                                                    schema::integer_range(Some(1), None),
                                                ),
                                                (
                                                    "startMilliseconds",
                                                    schema::integer_range(Some(0), None),
                                                ),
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
        &[
            "captureId",
            "kind",
            "name",
            "formatVersion",
            "phase",
            "createdAt",
            "path",
            "foldable",
        ],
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
