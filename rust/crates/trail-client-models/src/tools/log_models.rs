//! Log entries, the finite backfill and the archive export.

use serde::{Deserialize, Serialize};
use trail_api as api;

use crate::{
    ResponseMetadata, SafeDiagnostic, Timestamp, TrailClientError, TrailClientErrorCode,
    TrailErrorDetail,
};
use crate::{invalid_output, is_canonical_identifier, trimmed, wire_metadata};

crate::wire_enum! {
    /// The source of a finite log backfill. Application scope carries exactly one canonical
    /// application identifier; device scope carries none.
    LogBackfillScope {
        Device => "device",
        Application => "application",
    }
}

crate::wire_enum! {
    /// Trail's classification of a source log entry. `source_level` keeps the platform's own
    /// spelling when there is one.
    LogSeverity {
        Critical => "critical",
        Error => "error",
        Warning => "warning",
        Notice => "notice",
        Info => "info",
        Debug => "debug",
        Trace => "trace",
        Unknown => "unknown",
    }
}

crate::wire_enum! {
    /// Where a log entry came from: the platform log, or a React Native app's console and
    /// uncaught errors read through its inspector.
    LogSource {
        System => "system",
        Javascript => "javascript",
    }
}

/// One frame of a JavaScript stack; after Metro symbolicates it, `url` is the source file and
/// `is_internal` marks frames outside the app's own code.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct JavaScriptStackFrame {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub function_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub line: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub column: Option<i64>,
    #[serde(rename = "internal", default)]
    pub is_internal: bool,
}

/// The console call (`log`, `warn`, …) or uncaught exception behind a JavaScript entry, and its
/// stack.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct JavaScriptLogDetail {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub console_type: Option<String>,
    pub is_exception: bool,
    pub stack: Vec<JavaScriptStackFrame>,
}

fn system_source() -> LogSource {
    LogSource::System
}

/// One structured source log entry.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LogEntry {
    pub raw: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source_timestamp: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source_level: Option<String>,
    pub severity: LogSeverity,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tag: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub process: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub subsystem: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub category: Option<String>,
    #[serde(rename = "processId", skip_serializing_if = "Option::is_none")]
    pub process_id: Option<i64>,
    #[serde(rename = "threadId", skip_serializing_if = "Option::is_none")]
    pub thread_id: Option<i64>,
    #[serde(default = "system_source")]
    pub source: LogSource,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub javascript: Option<JavaScriptLogDetail>,
}

/// A bounded, finite log read with the exact request identity that produced it.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LogBackfillResult {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    pub scope: LogBackfillScope,
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    pub limit: i64,
    pub lookback_seconds: i64,
    /// The source the read was limited to; absent reads every source.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source: Option<LogSource>,
    pub entries: Vec<LogEntry>,
    pub truncated: bool,
    pub dropped_line_count: i64,
    pub diagnostics: Vec<SafeDiagnostic>,
    /// Where the Trail-held log ring starts (physical iPhone only); absent when the source has no
    /// such bound.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub coverage_start: Option<Timestamp>,
    pub metadata: ResponseMetadata,
}

/// The device log archive an explicit export wrote (physical iPhone only).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LogArchiveExport {
    /// The `.logarchive` directory on this computer.
    pub path: String,
    /// Bytes the device sent.
    pub bytes: i64,
    pub duration_milliseconds: i64,
    pub metadata: ResponseMetadata,
}

/// Limits and request semantics of a backfill, as the protocol states them.
pub struct LogBackfillContract;

impl LogBackfillContract {
    pub const MAXIMUM_LIMIT: i64 = 2000;
    pub const MAXIMUM_LOOKBACK_SECONDS: i64 = 300;

    pub const MAXIMUM_APPLICATION_ID_BYTES: usize = 255;
    pub const MAXIMUM_RAW_LINE_BYTES: usize = 256 * 1024;
    pub const MAXIMUM_AGGREGATE_RAW_BYTES: usize = 16 * 1024 * 1024;
    pub const MAXIMUM_MESSAGE_BYTES: usize = 128 * 1024;
    pub const MAXIMUM_SOURCE_TIMESTAMP_BYTES: usize = 256;
    pub const MAXIMUM_SOURCE_LEVEL_BYTES: usize = 64;
    pub const MAXIMUM_TAG_BYTES: usize = 4096;
    pub const MAXIMUM_PROCESS_BYTES: usize = 4096;
    pub const MAXIMUM_SUBSYSTEM_BYTES: usize = 4096;
    pub const MAXIMUM_CATEGORY_BYTES: usize = 4096;
    pub const MAXIMUM_DIAGNOSTICS: usize = 32;

    pub fn validate_request(
        scope: LogBackfillScope,
        application_id: Option<&str>,
        limit: i64,
        lookback_seconds: i64,
    ) -> Result<(), TrailClientError> {
        let out_of_range = |message: &str, field: &str, maximum: i64| {
            TrailClientError::new(TrailClientErrorCode::InvalidArgument, message).with_details(
                vec![
                    TrailErrorDetail::new("field", field),
                    TrailErrorDetail::new("minimum", "1"),
                    TrailErrorDetail::new("maximum", maximum.to_string()),
                ],
            )
        };
        if !(1..=Self::MAXIMUM_LIMIT).contains(&limit) {
            return Err(out_of_range(
                "Log backfill limit must be within the supported range.",
                "limit",
                Self::MAXIMUM_LIMIT,
            ));
        }
        if !(1..=Self::MAXIMUM_LOOKBACK_SECONDS).contains(&lookback_seconds) {
            return Err(out_of_range(
                "Log backfill lookback must be within the supported range.",
                "lookbackSeconds",
                Self::MAXIMUM_LOOKBACK_SECONDS,
            ));
        }
        if !Self::is_request_canonical(scope, application_id) {
            let message = match scope {
                LogBackfillScope::Device => {
                    "Device-scoped log backfill must not include an application identifier."
                }
                LogBackfillScope::Application => {
                    "Application-scoped log backfill requires a canonical bundle identifier."
                }
            };
            return Err(
                TrailClientError::new(TrailClientErrorCode::InvalidArgument, message).with_details(
                    vec![
                        TrailErrorDetail::new("scope", scope.as_str()),
                        TrailErrorDetail::new("field", "applicationId"),
                    ],
                ),
            );
        }
        Ok(())
    }

    pub fn is_request_canonical(scope: LogBackfillScope, application_id: Option<&str>) -> bool {
        match scope {
            LogBackfillScope::Device => application_id.is_none(),
            LogBackfillScope::Application => application_id.is_some_and(Self::is_bundle_id),
        }
    }

    fn is_bundle_id(value: &str) -> bool {
        value.len() <= Self::MAXIMUM_APPLICATION_ID_BYTES
            && trimmed(value) == value
            && value.split('.').all(Self::is_bundle_label)
    }

    fn is_bundle_label(label: &str) -> bool {
        let bytes = label.as_bytes();
        let (Some(first), Some(last)) = (bytes.first(), bytes.last()) else {
            return false;
        };
        first.is_ascii_alphanumeric()
            && (last.is_ascii_alphanumeric() || *last == b'_')
            && bytes
                .iter()
                .all(|byte| byte.is_ascii_alphanumeric() || *byte == b'-' || *byte == b'_')
    }
}

// --- Wire ---

impl From<LogBackfillScope> for api::LogBackfillScope {
    fn from(source: LogBackfillScope) -> Self {
        match source {
            LogBackfillScope::Device => Self::Device,
            LogBackfillScope::Application => Self::Application,
        }
    }
}

impl From<LogSource> for api::LogSource {
    fn from(source: LogSource) -> Self {
        match source {
            LogSource::System => Self::System,
            LogSource::Javascript => Self::Javascript,
        }
    }
}

fn log_source(source: api::LogSource) -> LogSource {
    match source {
        api::LogSource::System => LogSource::System,
        api::LogSource::Javascript => LogSource::Javascript,
    }
}

impl From<api::JavaScriptStackFrame> for JavaScriptStackFrame {
    fn from(source: api::JavaScriptStackFrame) -> Self {
        Self {
            function_name: source.function_name,
            url: source.url,
            line: source.line,
            column: source.column,
            is_internal: source.internal.unwrap_or(false),
        }
    }
}

impl TryFrom<api::LogEntry> for LogEntry {
    type Error = TrailClientError;

    fn try_from(source: api::LogEntry) -> Result<Self, TrailClientError> {
        type Limits = LogBackfillContract;
        let bounded = |value: &Option<String>, maximum: usize| {
            value.as_ref().is_none_or(|v| v.len() <= maximum)
        };
        let severity = LogSeverity::from_raw(source.severity.as_str()).filter(|_| {
            !source.raw.is_empty()
                && source.raw.len() <= Limits::MAXIMUM_RAW_LINE_BYTES
                && source.message.len() <= Limits::MAXIMUM_MESSAGE_BYTES
                && bounded(
                    &source.source_timestamp,
                    Limits::MAXIMUM_SOURCE_TIMESTAMP_BYTES,
                )
                && bounded(&source.source_level, Limits::MAXIMUM_SOURCE_LEVEL_BYTES)
                && bounded(&source.tag, Limits::MAXIMUM_TAG_BYTES)
                && bounded(&source.process, Limits::MAXIMUM_PROCESS_BYTES)
                && bounded(&source.subsystem, Limits::MAXIMUM_SUBSYSTEM_BYTES)
                && bounded(&source.category, Limits::MAXIMUM_CATEGORY_BYTES)
                && source.process_id.is_none_or(|value| value >= 0)
                && source.thread_id.is_none_or(|value| value >= 0)
        });
        let Some(severity) = severity else {
            return Err(invalid_output("logBackfill.entry"));
        };
        Ok(Self {
            raw: source.raw,
            source_timestamp: source.source_timestamp,
            source_level: source.source_level,
            severity,
            message: source.message,
            tag: source.tag,
            process: source.process,
            subsystem: source.subsystem,
            category: source.category,
            process_id: source.process_id,
            thread_id: source.thread_id,
            source: source.source.map_or(LogSource::System, log_source),
            javascript: source.javascript.map(|detail| JavaScriptLogDetail {
                console_type: detail.console_type,
                is_exception: detail.is_exception,
                stack: detail.stack.into_iter().map(Into::into).collect(),
            }),
        })
    }
}

fn backfill_diagnostic(source: api::SafeDiagnostic) -> Result<SafeDiagnostic, TrailClientError> {
    let fields = source.fields.unwrap_or_default();
    if source.code.is_empty()
        || source.message.is_empty()
        || fields.iter().any(|field| field.key.is_empty())
    {
        return Err(invalid_output("logBackfill.diagnostic"));
    }
    Ok(SafeDiagnostic {
        code: source.code,
        message: source.message,
        fields: fields
            .into_iter()
            .map(|field| TrailErrorDetail::new(field.key, field.value))
            .collect(),
    })
}

/// Caps the aggregate before mapping entries, without adding up a hostile count past a bound.
fn aggregate_raw_bytes_are_bounded(entries: &[api::LogEntry]) -> bool {
    entries
        .iter()
        .try_fold(
            LogBackfillContract::MAXIMUM_AGGREGATE_RAW_BYTES,
            |left, entry| left.checked_sub(entry.raw.len()),
        )
        .is_some()
}

impl TryFrom<api::LogBackfillResponse> for LogBackfillResult {
    type Error = TrailClientError;

    fn try_from(source: api::LogBackfillResponse) -> Result<Self, TrailClientError> {
        type Limits = LogBackfillContract;
        let invalid = || invalid_output("logBackfill.response");
        let generation = u64::try_from(source.generation).ok().filter(|v| *v > 0);
        let scope = LogBackfillScope::from_raw(source.scope.as_str());
        let (Some(generation), Some(scope)) = (generation, scope) else {
            return Err(invalid());
        };
        if !is_canonical_identifier(&source.device_id)
            || source.session_id.is_empty()
            || !(1..=Limits::MAXIMUM_LIMIT).contains(&source.limit)
            || !(1..=Limits::MAXIMUM_LOOKBACK_SECONDS).contains(&source.lookback_seconds)
            || i64::try_from(source.entries.len()).is_ok_and(|count| count > source.limit)
            || !aggregate_raw_bytes_are_bounded(&source.entries)
            || source.diagnostics.len() > Limits::MAXIMUM_DIAGNOSTICS
            || source.dropped_line_count < 0
            || source.truncated != (source.dropped_line_count > 0)
            || !Limits::is_request_canonical(scope, source.application_id.as_deref())
            || source.metadata.correlation_id.is_empty()
        {
            return Err(invalid());
        }
        let coverage_start = source
            .coverage_start
            .map(|text| Timestamp::parse(&text).ok_or_else(invalid))
            .transpose()?;
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            scope,
            application_id: source.application_id,
            limit: source.limit,
            lookback_seconds: source.lookback_seconds,
            source: source.source.map(log_source),
            entries: source
                .entries
                .into_iter()
                .map(LogEntry::try_from)
                .collect::<Result<_, _>>()?,
            truncated: source.truncated,
            dropped_line_count: source.dropped_line_count,
            diagnostics: source
                .diagnostics
                .into_iter()
                .map(backfill_diagnostic)
                .collect::<Result<_, _>>()?,
            coverage_start,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<api::LogArchiveExportResponse> for LogArchiveExport {
    type Error = TrailClientError;

    fn try_from(source: api::LogArchiveExportResponse) -> Result<Self, TrailClientError> {
        if source.path.is_empty()
            || source.bytes < 0
            || source.duration_ms < 0
            || source.metadata.correlation_id.is_empty()
        {
            return Err(invalid_output("logArchiveExport.response"));
        }
        Ok(Self {
            path: source.path,
            bytes: source.bytes,
            duration_milliseconds: source.duration_ms,
            metadata: wire_metadata(source.metadata),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};

    const APPLICATION: &str = "com.example.app";

    fn entry() -> Value {
        json!({
            "raw": "{\"eventMessage\":\"Loaded\"}", "sourceTimestamp": "2026-08-02T13:00:00Z",
            "sourceLevel": "default", "severity": "info", "message": "Loaded", "tag": "Trail",
            "process": "Sample", "subsystem": APPLICATION, "category": "lifecycle",
            "processId": 103, "threadId": 4
        })
    }

    fn diagnostic() -> Value {
        json!({"code": "source_limited", "message": "The source omitted older lines.",
               "fields": [{"key": "source", "value": "unified-log"}]})
    }

    fn response() -> Value {
        json!({
            "deviceId": "ios-simulator:fixture", "sessionId": "session-logs", "generation": 7,
            "scope": "application", "applicationId": APPLICATION, "limit": 17,
            "lookbackSeconds": 45, "entries": [entry()], "truncated": false,
            "droppedLineCount": 0, "diagnostics": [diagnostic()],
            "metadata": {"protocolVersion": {"major": 0, "minor": 5}, "correlationId": "corr-logs"}
        })
    }

    fn read(value: Value) -> Result<LogBackfillResult, TrailClientError> {
        LogBackfillResult::try_from(
            serde_json::from_value::<api::LogBackfillResponse>(value).unwrap(),
        )
    }

    #[test]
    fn a_backfill_maps_its_bounded_result() {
        let result = read(response()).unwrap();
        assert_eq!(
            (result.generation, result.limit, result.lookback_seconds),
            (7, 17, 45)
        );
        assert_eq!(result.scope, LogBackfillScope::Application);
        assert_eq!(result.entries[0].severity, LogSeverity::Info);
        assert_eq!(result.entries[0].process_id, Some(103));
        assert_eq!(result.entries[0].source, LogSource::System);
        assert_eq!(result.diagnostics[0].code, "source_limited");
        assert_eq!(result.coverage_start, None);
        assert!(
            !serde_json::to_string(&result)
                .unwrap()
                .contains("coverageStart")
        );
    }

    #[test]
    fn a_backfill_keeps_coverage_start() {
        let mut value = response();
        value["coverageStart"] = json!("2026-08-02T12:00:00Z");
        assert_eq!(
            read(value).unwrap().coverage_start,
            Timestamp::parse("2026-08-02T12:00:00Z")
        );
    }

    #[test]
    fn malformed_output_is_rejected() {
        let with_entry = |key: &str, value: Value| {
            let mut changed = entry();
            changed[key] = value;
            let mut output = response();
            output["entries"] = json!([changed]);
            output
        };
        let with = |key: &str, value: Value| {
            let mut output = response();
            output[key] = value;
            output
        };
        let mut largest = entry();
        largest["raw"] = json!("x".repeat(256 * 1024));
        let mut one = entry();
        one["raw"] = json!("x");
        let mut aggregate = vec![largest; 64];
        aggregate.push(one);
        let mut excess_aggregate = with("entries", Value::Array(aggregate));
        excess_aggregate["limit"] = json!(65);

        let corruptions = [
            with_entry("raw", json!("")),
            with_entry("raw", json!("x".repeat(256 * 1024 + 1))),
            excess_aggregate,
            with_entry("message", json!("x".repeat(128 * 1024 + 1))),
            with_entry("processId", json!(-1)),
            with("entries", Value::Array(vec![entry(); 18])),
            with("diagnostics", Value::Array(vec![diagnostic(); 33])),
            with("truncated", json!(true)),
            with("droppedLineCount", json!(1)),
            with(
                "diagnostics",
                json!([{"code": "", "message": "Missing code.", "fields": []}]),
            ),
        ];
        for (index, corrupted) in corruptions.into_iter().enumerate() {
            let error = read(corrupted).expect_err(&format!("corruption {index}"));
            assert_eq!(error.code, TrailClientErrorCode::ProtocolMismatch);
        }
    }

    #[test]
    fn requests_are_checked_before_they_are_sent() {
        let check = |scope, application, limit, lookback| {
            LogBackfillContract::validate_request(scope, application, limit, lookback)
                .map_err(|error| error.detail("field").unwrap_or_default().to_owned())
        };
        use LogBackfillScope::{Application, Device};
        assert_eq!(check(Device, None, 1, 1), Ok(()));
        assert_eq!(check(Application, Some(APPLICATION), 2000, 300), Ok(()));
        assert_eq!(check(Device, None, 0, 1), Err("limit".into()));
        assert_eq!(check(Device, None, 1, 301), Err("lookbackSeconds".into()));
        for bad in [
            None,
            Some("com..app"),
            Some(" com.app"),
            Some("com.-app"),
            Some("com.app-"),
        ] {
            assert_eq!(check(Application, bad, 1, 1), Err("applicationId".into()));
        }
        assert_eq!(
            check(Device, Some(APPLICATION), 1, 1),
            Err("applicationId".into())
        );
    }

    #[test]
    fn an_entry_without_source_or_internal_reads_the_defaults() {
        let decoded: LogEntry = serde_json::from_str(
            r#"{"raw":"r","severity":"error","message":"m","javascript":{"isException":true,"stack":[{"line":3}]}}"#,
        )
        .unwrap();
        assert_eq!(
            serde_json::to_string(&decoded).unwrap(),
            r#"{"raw":"r","severity":"error","message":"m","source":"system","javascript":{"isException":true,"stack":[{"line":3,"internal":false}]}}"#
        );
    }
}
