//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, ToolSplit, answer, refuse};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use serde_json::json;
use std::time::Duration;
use time::OffsetDateTime;
use trail_api as api;
use trail_client_models::{CrashListQuery, CrashReport, CrashSummary, ResponseMetadata};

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
            ("application", schema::object(&[("build", schema::string()), ("version", schema::string())], &[])),
            ("applicationId", schema::string()),
            ("completeness", schema::enumeration(&["provisional", "complete"])),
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
            ("pendingReason", schema::enumeration(&["awaiting_system_report", "system_report_not_found"])),
            ("pid", schema::integer()),
            ("processName", schema::string()),
            ("processRole", schema::enumeration(&["application", "system"])),
        ],
        &["id", "deviceId", "processName", "processRole", "discovery", "kind", "completeness", "occurredAt", "frames"],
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
            ("application", schema::object(&[("build", schema::string()), ("version", schema::string())], &[])),
            ("applicationId", schema::string()),
            ("completeness", schema::enumeration(&["provisional", "complete"])),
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
            ("pendingReason", schema::enumeration(&["awaiting_system_report", "system_report_not_found"])),
            ("pid", schema::integer()),
            ("processName", schema::string()),
            ("processRole", schema::enumeration(&["application", "system"])),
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
        &["id", "deviceId", "processName", "processRole", "discovery", "kind", "completeness", "occurredAt", "sources"],
    )
}

pub(super) fn bind(handlers: &mut Handlers) {
    let list = ToolSplit::of(&["list"]).without(&["crashId", "detail", "waitSeconds"]).by("action");
    let read = ToolSplit::of(&["read"])
        .without(&["deviceId", "applicationId", "since", "includeSystem", "limit"])
        .by("action");
    handlers.split("list_crashes", list, run);
    handlers.split("get_crash", read, run);
}

const MAXIMUM_WAIT_SECONDS: u64 = 30;

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "camelCase")]
enum Action {
    List,
    Read,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    action: Action,
    device_id: Option<String>,
    application_id: Option<String>,
    since: Option<String>,
    include_system: Option<bool>,
    limit: Option<i64>,
    crash_id: Option<String>,
    detail: Option<api::CrashDetail>,
    wait_seconds: Option<i64>,
}

#[derive(Serialize)]
struct Listed<'a> {
    crashes: &'a [CrashSummary],
    metadata: &'a ResponseMetadata,
}

#[derive(Serialize)]
struct Read<'a> {
    crash: &'a CrashSummary,
    #[serde(skip_serializing_if = "Option::is_none")]
    report: Option<&'a CrashReport>,
    path: &'a str,
    metadata: &'a ResponseMetadata,
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: Arguments = decode(
        arguments,
        &["action", "deviceId", "applicationId", "since", "includeSystem", "limit", "crashId", "detail", "waitSeconds"],
    )?;
    match arguments.action {
        Action::List => list(context, arguments).await,
        Action::Read => read(context, arguments).await,
    }
}

async fn list(context: ToolContext, arguments: Arguments) -> ToolAnswer {
    let now = OffsetDateTime::now_utc();
    let query = CrashListQuery {
        device_id: context.device_filter(arguments.device_id.as_deref())?,
        application_id: arguments.application_id,
        since: arguments.since.map(|since| CrashListQuery::since_parsing(&since, now)).transpose()?,
        include_system: arguments.include_system.unwrap_or(false),
        limit: arguments.limit,
    };
    let result = context.client.list_crashes(query).await?;
    let text = match result.crashes.len() {
        0 => "No crashes.".to_owned(),
        count => format!("{count} crash(es)."),
    };
    answer(&text, &Listed { crashes: &result.crashes, metadata: &result.metadata })
}

async fn read(context: ToolContext, arguments: Arguments) -> ToolAnswer {
    let Some(crash) = arguments.crash_id.filter(|id| !id.is_empty()) else {
        return refuse("Missing required argument: crashId.");
    };
    let wait = match arguments.wait_seconds.map(u64::try_from) {
        None => None,
        Some(Ok(seconds)) if seconds <= MAXIMUM_WAIT_SECONDS => Some(Duration::from_secs(seconds)),
        Some(_) => return refuse(format!("waitSeconds is between 0 and {MAXIMUM_WAIT_SECONDS}.")),
    };
    let detail = arguments.detail.unwrap_or(api::CrashDetail::Summary);
    let result = context.client.read_crash(&crash, detail, wait).await?;
    let summary = &result.summary;
    let mut text = format!("{}: {}, {}", summary.id, summary.kind.as_str(), summary.completeness.as_str());
    if let Some(headline) = summary.headline() {
        text += &format!(" — {headline}");
    }
    answer(
        &text,
        &Read { crash: summary, report: result.report.as_ref(), path: &result.path, metadata: &result.metadata },
    )
}
