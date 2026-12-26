//! Parses bounded `log show --style ndjson` output into Trail's neutral log model.
//!
//! Parsing never normalizes or regenerates `raw`: when an entry is accepted, its raw value is
//! exactly the line retained by the native tail reader. Invalid or too-large records are
//! deliberately omitted rather than leaking an unbounded source field past the Tool boundary.

use serde_json::{Map, Value};
use trail_device::{DiagnosticField, SafeDiagnostic};
use trail_diagnostics::{LogBackfillLimits, LogBackfillProviderPayload, LogBackfillRequest, LogEntry, LogSeverity};

type Object = Map<String, Value>;

/// What one line of a live `log stream` is.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IosLogFollowLine {
    Entry(Box<LogEntry>),
    Ignored,
    Malformed,
    Oversized,
}

#[derive(Debug, Clone, Copy, Default)]
pub struct IosLogBackfillParser;

impl IosLogBackfillParser {
    pub fn new() -> Self {
        Self
    }

    pub fn parse_follow_line(&self, raw: &str, maximum_raw_line_bytes: usize) -> IosLogFollowLine {
        if raw.len() > maximum_raw_line_bytes {
            return IosLogFollowLine::Oversized;
        }
        let Ok(Value::Object(object)) = serde_json::from_str::<Value>(raw) else {
            return IosLogFollowLine::Malformed;
        };
        if is_terminal_summary_control_record(&object) || is_own_log_show_acquisition_event(&object) {
            return IosLogFollowLine::Ignored;
        }

        let source_timestamp = string(&object, &["timestamp", "date", "time", "machTimestamp"]);
        let source_level = string(&object, &["messageType", "level", "priority", "type"]);
        let message =
            string(&object, &["eventMessage", "message", "composedMessage", "msg", "text"]).unwrap_or_default();
        let process = string(&object, &["process", "processName", "sender"])
            .or_else(|| basename(string(&object, &["processImagePath", "senderImagePath"])));
        let subsystem = string(&object, &["subsystem"]);
        let category = string(&object, &["category"]);
        let explicit_tag = string(&object, &["tag"]);
        let tag = subsystem.or(category).or(explicit_tag).or(process);
        let process_id = integer(&object, &["processIdentifier", "processID", "pid", "processId"]);
        let thread_id = integer(&object, &["threadIdentifier", "threadID", "tid", "threadId"]);

        let bytes = |value: Option<&str>| value.map_or(0, str::len);
        let fits = bytes(source_timestamp) <= LogBackfillLimits::MAXIMUM_SOURCE_TIMESTAMP_BYTES
            && bytes(source_level) <= LogBackfillLimits::MAXIMUM_SOURCE_LEVEL_BYTES
            && message.len() <= LogBackfillLimits::MAXIMUM_MESSAGE_BYTES
            && bytes(tag) <= LogBackfillLimits::MAXIMUM_TAG_BYTES
            && bytes(process) <= LogBackfillLimits::MAXIMUM_PROCESS_BYTES
            && bytes(subsystem) <= LogBackfillLimits::MAXIMUM_SUBSYSTEM_BYTES
            && bytes(category) <= LogBackfillLimits::MAXIMUM_CATEGORY_BYTES;
        if !fits {
            return IosLogFollowLine::Oversized;
        }

        let owned = |value: Option<&str>| value.map(str::to_owned);
        let mut entry = LogEntry::new(raw, severity(source_level), message);
        entry.source_timestamp = owned(source_timestamp);
        entry.source_level = owned(source_level);
        entry.tag = owned(tag);
        entry.process = owned(process);
        entry.subsystem = owned(subsystem);
        entry.category = owned(category);
        entry.process_id = process_id;
        entry.thread_id = thread_id;
        IosLogFollowLine::Entry(Box::new(entry))
    }

    pub fn parse(
        &self,
        retained_lines: &[String],
        request: &LogBackfillRequest,
        max_line_bytes: usize,
        tail_discarded_line_count: i64,
    ) -> LogBackfillProviderPayload {
        let mut entries: Vec<LogEntry> = Vec::new();
        let (mut malformed, mut oversized) = (0_i64, 0_i64);
        let maximum_raw_line_bytes = max_line_bytes.clamp(1, LogBackfillLimits::MAXIMUM_RAW_LINE_BYTES);

        for raw in retained_lines {
            match self.parse_follow_line(raw, maximum_raw_line_bytes) {
                IosLogFollowLine::Entry(entry) => entries.push(*entry),
                IosLogFollowLine::Ignored => {}
                IosLogFollowLine::Malformed => malformed += 1,
                IosLogFollowLine::Oversized => oversized += 1,
            }
        }

        let limit = usize::try_from(request.limit).unwrap_or(0);
        let result_limited_count = entries.len().saturating_sub(limit);
        entries.drain(..result_limited_count);
        let result_limited = i64::try_from(result_limited_count).unwrap_or(i64::MAX);
        let dropped = [tail_discarded_line_count, malformed, oversized, result_limited]
            .into_iter()
            .fold(0_i64, |sum, next| if next > 0 { sum.saturating_add(next) } else { sum });
        LogBackfillProviderPayload {
            entries,
            truncated: dropped > 0,
            dropped_line_count: dropped,
            diagnostics: diagnostics(tail_discarded_line_count, malformed, oversized, result_limited),
            coverage_start: None,
        }
    }
}

fn diagnostics(tail_discarded: i64, malformed: i64, oversized: i64, result_limited: i64) -> Vec<SafeDiagnostic> {
    [
        (
            tail_discarded,
            "ios_simulator_log_tail_truncated",
            "Some log lines were omitted by the bounded native log reader.",
        ),
        (malformed, "ios_simulator_log_lines_malformed", "Some iOS Simulator log lines were not valid NDJSON records."),
        (
            oversized,
            "ios_simulator_log_lines_oversized",
            "Some iOS Simulator log lines exceeded the supported size limit.",
        ),
        (
            result_limited,
            "ios_simulator_log_result_limited",
            "Some older log lines were omitted to honor the requested limit.",
        ),
    ]
    .into_iter()
    .filter(|(count, _, _)| *count > 0)
    .map(|(count, code, message)| {
        SafeDiagnostic::new(code, message, vec![DiagnosticField::new("count", count.to_string())])
    })
    .collect()
}

/// The first of `keys` holding a non-empty text.
fn string<'a>(object: &'a Object, keys: &[&str]) -> Option<&'a str> {
    keys.iter().find_map(|key| object.get(*key).and_then(Value::as_str).filter(|value| !value.is_empty()))
}

/// `log show --style ndjson` appends one terminal summary such as `{"count":21283,"finished":1}`.
/// It is protocol control data, not a log entry.
///
/// Requiring exactly those two numeric keys makes this deliberately conservative: an actual event
/// that happens to include `count` and `finished` is still parsed whenever it includes its own
/// event/message/timestamp/process field (or any other payload field).
fn is_terminal_summary_control_record(object: &Object) -> bool {
    object.len() == 2
        && object.get("count").and_then(non_negative_integer).is_some()
        && object.get("finished").and_then(non_negative_integer) == Some(1)
}

/// `log show` can write an acquisition notice into the same unified log that it is reading. It is
/// not a device/app event and, at small limits, would otherwise crowd out the very data requested
/// by the caller. Every condition is intentionally exact so a real log that merely resembles this
/// notice remains observable.
fn is_own_log_show_acquisition_event(object: &Object) -> bool {
    let text = |key: &str| object.get(key).and_then(Value::as_str);
    basename(text("processImagePath")) == Some("log")
        && text("subsystem") == Some("com.apple.log")
        && text("eventMessage").is_some_and(|message| {
            message.starts_with("log run noninteractively") && message.contains("args: 'log' 'show'")
        })
}

fn integral(number: f64) -> Option<i64> {
    // `as` saturates, and the range is checked first.
    (number.is_finite() && number >= 0.0 && number.trunc() == number && number <= i64::MAX as f64)
        .then_some(number as i64)
}

fn non_negative_integer(value: &Value) -> Option<i64> {
    value.as_i64().filter(|number| *number >= 0).or_else(|| value.as_f64().and_then(integral))
}

/// A process or thread id: a number, a boolean (the property list bridge reads one as 0 or 1) or
/// a text of digits.
fn integer(object: &Object, keys: &[&str]) -> Option<i64> {
    keys.iter().find_map(|key| match object.get(*key)? {
        Value::Bool(flag) => Some(i64::from(*flag)),
        value @ Value::Number(_) => non_negative_integer(value),
        Value::String(text) if !text.is_empty() && text.bytes().all(|byte| byte.is_ascii_digit()) => text.parse().ok(),
        _ => None,
    })
}

fn basename(path: Option<&str>) -> Option<&str> {
    let path = path.filter(|path| !path.is_empty())?;
    Some(path.split('/').rfind(|component| !component.is_empty()).unwrap_or(path))
}

fn severity(source_level: Option<&str>) -> LogSeverity {
    match source_level.map(|level| level.trim().to_lowercase()).as_deref() {
        Some("critical" | "fatal" | "fault" | "panic") => LogSeverity::Critical,
        Some("error" | "err") => LogSeverity::Error,
        Some("warning" | "warn") => LogSeverity::Warning,
        Some("notice") => LogSeverity::Notice,
        Some("default" | "info" | "information") => LogSeverity::Info,
        Some("debug" | "verbose") => LogSeverity::Debug,
        Some("trace") => LogSeverity::Trace,
        _ => LogSeverity::Unknown,
    }
}
