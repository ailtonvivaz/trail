//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use serde_json::Value;
use serde_json::json;

pub(crate) fn list_crashes() -> Tool {
    Tool {
        name: "list_crashes".into(),
        title: "List Crashes".into(),
        description: "Lists the crashes Trail saw on the devices (live) and found in the system's reports (history), newest first; every field is what the evidence said. Use it between steps to check nothing crashed, or when an action fails with application_crashed (it carries crashId; read it with get_crash). Filter by deviceId (omitted: TRAIL_DEVICE when set, else every device), applicationId, `since` (a duration like 10m or an ISO 8601 instant); system processes only with includeSystem; limit 1-1000, default 50.".into(),
        input_schema: schema::as_root(json!({"additionalProperties": false,"properties": json!({"action": schema::constant_string("list"),"applicationId": schema::described_string("list: only this app's crashes (bundle id / package)."),"deviceId": support::device_id_schema(),"includeSystem": schema::boolean(),"limit": schema::integer_range(Some(1), Some(1000)),"since": schema::described_string("list: only crashes since a duration back (30s, 10m, 2h, 1d) or an ISO 8601 instant.")}),"required": [],"type": "object"})),
        annotations: support::read_only_annotations("List Crashes"),
        output_schema: Some(schema::root_object(&[("crash", crash_schema()),("crashes", crashes_schema()),("metadata", common::response_metadata()),("path", schema::string()),("report", report_schema())], &["metadata"])),
        meta: None,
    }
}

pub(crate) fn get_crash() -> Tool {
    Tool {
        name: "get_crash".into(),
        title: "Get Crash".into(),
        description: "Reads one crash by crashId (or a unique start of it). `detail` summary (default: message, exception, first frames) or full (whole crashed thread, exception and JavaScript frames, raw sources). A provisional crash's system report lands seconds later: `waitSeconds` (up to 30) waits for it and returns what there is at the deadline, `completeness` saying which.".into(),
        input_schema: schema::as_root(json!({"additionalProperties": false,"properties": json!({"action": schema::constant_string("read"),"crashId": schema::described_string("read: a crash id, or a unique start of one."),"detail": schema::enumeration(&["summary","full"]),"waitSeconds": schema::integer_range(Some(0), Some(30))}),"required": [],"type": "object"})),
        annotations: support::read_only_annotations("Get Crash"),
        output_schema: Some(schema::root_object(&[("crash", crash_schema()),("crashes", crashes_schema()),("metadata", common::response_metadata()),("path", schema::string()),("report", report_schema())], &["metadata"])),
        meta: None,
    }
}

fn crash_schema() -> Value {
    schema::object(
        &[
            (
                "application",
                schema::object(
                    &[("build", schema::string()), ("version", schema::string())],
                    &[],
                ),
            ),
            ("applicationId", schema::string()),
            (
                "completeness",
                schema::enumeration(&["provisional", "complete"]),
            ),
            ("deviceId", schema::string()),
            ("discovery", schema::enumeration(&["live", "history"])),
            ("exception", exception_schema()),
            ("frames", frames_schema()),
            ("id", schema::string()),
            (
                "kind",
                schema::enumeration(&[
                    "signal",
                    "objc_exception",
                    "swift_fatal",
                    "java_exception",
                    "native_signal",
                    "anr",
                    "js_fatal",
                    "unknown",
                ]),
            ),
            ("message", schema::string()),
            ("occurredAt", schema::string()),
            (
                "pendingReason",
                schema::enumeration(&["awaiting_system_report", "system_report_not_found"]),
            ),
            ("pid", schema::integer()),
            ("processName", schema::string()),
            (
                "processRole",
                schema::enumeration(&["application", "system"]),
            ),
        ],
        &[
            "id",
            "deviceId",
            "processName",
            "processRole",
            "discovery",
            "kind",
            "completeness",
            "occurredAt",
            "frames",
        ],
    )
}

fn exception_schema() -> Value {
    schema::object(
        &[
            ("codes", schema::string()),
            ("signal", schema::string()),
            ("subtype", schema::string()),
            ("termination", schema::string()),
            ("type", schema::string()),
        ],
        &[],
    )
}

fn frames_schema() -> Value {
    schema::array(schema::object(
        &[
            ("file", schema::string()),
            ("image", schema::string()),
            ("imageOffset", schema::integer_range(Some(0), None)),
            ("index", schema::integer_range(Some(0), None)),
            ("line", schema::integer_range(Some(0), None)),
            ("raw", schema::string()),
            ("symbol", schema::string()),
            ("symbolOffset", schema::integer()),
        ],
        &["index"],
    ))
}

fn crashes_schema() -> Value {
    schema::array(crash_schema())
}

fn report_schema() -> Value {
    schema::object(
        &[
            (
                "application",
                schema::object(
                    &[("build", schema::string()), ("version", schema::string())],
                    &[],
                ),
            ),
            ("applicationId", schema::string()),
            (
                "completeness",
                schema::enumeration(&["provisional", "complete"]),
            ),
            (
                "crashedThread",
                schema::object(
                    &[
                        ("frames", frames_schema()),
                        ("index", schema::integer_range(Some(0), None)),
                        ("name", schema::string()),
                        ("queue", schema::string()),
                    ],
                    &["frames"],
                ),
            ),
            ("deviceId", schema::string()),
            ("discovery", schema::enumeration(&["live", "history"])),
            ("exception", exception_schema()),
            ("exceptionFrames", frames_schema()),
            ("id", schema::string()),
            (
                "javascriptFrames",
                schema::array(schema::object(
                    &[
                        ("column", schema::integer_range(Some(0), None)),
                        ("functionName", schema::string()),
                        ("internal", schema::boolean()),
                        ("line", schema::integer_range(Some(0), None)),
                        ("url", schema::string()),
                    ],
                    &[],
                )),
            ),
            (
                "kind",
                schema::enumeration(&[
                    "signal",
                    "objc_exception",
                    "swift_fatal",
                    "java_exception",
                    "native_signal",
                    "anr",
                    "js_fatal",
                    "unknown",
                ]),
            ),
            ("message", schema::string()),
            ("occurredAt", schema::string()),
            ("osVersion", schema::string()),
            (
                "pendingReason",
                schema::enumeration(&["awaiting_system_report", "system_report_not_found"]),
            ),
            ("pid", schema::integer()),
            ("processName", schema::string()),
            (
                "processRole",
                schema::enumeration(&["application", "system"]),
            ),
            (
                "sources",
                schema::array(schema::object(
                    &[
                        ("capturedAt", schema::string()),
                        ("excerpt", schema::string()),
                        ("file", schema::string()),
                        (
                            "kind",
                            schema::enumeration(&[
                                "process_exit",
                                "process_log",
                                "system_report",
                                "crash_buffer",
                                "dropbox",
                                "tombstone",
                            ]),
                        ),
                        ("reference", schema::string()),
                        ("systemReportId", schema::string()),
                    ],
                    &["kind", "capturedAt"],
                )),
            ),
            ("systemReportId", schema::string()),
        ],
        &[
            "id",
            "deviceId",
            "processName",
            "processRole",
            "discovery",
            "kind",
            "completeness",
            "occurredAt",
            "sources",
        ],
    )
}
