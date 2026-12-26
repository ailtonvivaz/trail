use crate::urls;
use serde::Deserialize;
use serde_json::Value;
use std::time::{Duration, UNIX_EPOCH};
use trail_diagnostics::{JavaScriptLogDetail, JavaScriptStackFrame, LogEntry, LogSeverity, LogSource, LogSourceMerge};
use unicode_segmentation::UnicodeSegmentation;

/// Turns a React Native inspector's console calls and uncaught exceptions into log entries.
///
/// Arguments are formatted from what the event already carries (values, `description`,
/// `preview`), never by calling back into the app: a replayed message may refer to objects the
/// runtime no longer holds, and a log read must not run code in the app.
pub struct ReactNativeConsoleMapper;

#[derive(Deserialize)]
struct ConsoleCall {
    #[serde(rename = "type")]
    kind: Option<String>,
    args: Vec<RemoteObject>,
    timestamp: Option<f64>,
    context: Option<String>,
    #[serde(rename = "stackTrace")]
    stack_trace: Option<StackTrace>,
}

#[derive(Deserialize)]
struct ExceptionThrown {
    timestamp: Option<f64>,
    #[serde(rename = "exceptionDetails")]
    exception_details: ExceptionDetails,
}

#[derive(Deserialize)]
struct ExceptionDetails {
    text: Option<String>,
    exception: Option<RemoteObject>,
    #[serde(rename = "stackTrace")]
    stack_trace: Option<StackTrace>,
}

#[derive(Deserialize)]
struct StackTrace {
    #[serde(rename = "callFrames")]
    call_frames: Vec<CallFrame>,
}

#[derive(Deserialize)]
struct CallFrame {
    #[serde(rename = "functionName")]
    function_name: Option<String>,
    url: Option<String>,
    #[serde(rename = "lineNumber")]
    line_number: Option<i64>,
    #[serde(rename = "columnNumber")]
    column_number: Option<i64>,
}

#[derive(Deserialize)]
struct RemoteObject {
    #[serde(rename = "type")]
    kind: String,
    subtype: Option<String>,
    #[serde(rename = "className")]
    class_name: Option<String>,
    value: Option<Value>,
    #[serde(rename = "unserializableValue")]
    unserializable_value: Option<String>,
    description: Option<String>,
    preview: Option<ObjectPreview>,
}

#[derive(Deserialize)]
struct ObjectPreview {
    subtype: Option<String>,
    description: Option<String>,
    overflow: Option<bool>,
    properties: Option<Vec<PropertyPreview>>,
}

#[derive(Deserialize)]
struct PropertyPreview {
    name: String,
    #[serde(rename = "type")]
    kind: Option<String>,
    value: Option<String>,
    subtype: Option<String>,
}

impl PropertyPreview {
    fn shown(&self) -> String {
        if self.kind.as_deref() == Some("string") {
            return format!("\"{}\"", self.value.as_deref().unwrap_or(""));
        }
        if self.subtype.as_deref() == Some("null") {
            return "null".into();
        }
        self.value.clone().or_else(|| self.kind.clone()).unwrap_or_else(|| "?".into())
    }
}

impl ReactNativeConsoleMapper {
    pub const MAXIMUM_MESSAGE_BYTES: usize = 131_072;
    pub const MAXIMUM_RAW_BYTES: usize = 262_144;

    /// An entry for `Runtime.consoleAPICalled`, or `None` for the inspector's own notices.
    pub fn console_call(params: &str) -> Result<Option<LogEntry>, serde_json::Error> {
        let call: ConsoleCall = serde_json::from_str(params)?;
        // The agent greets every new session ("unsupported debugging client"); it is not the app's.
        if call.context.as_deref().is_some_and(|context| context.contains("InstanceAgent")) {
            return Ok(None);
        }
        let message = call.args.iter().map(format_object).collect::<Vec<_>>().join(" ");
        let mut entry = LogEntry::new(
            bounded(params, Self::MAXIMUM_RAW_BYTES),
            severity(call.kind.as_deref()),
            bounded(&message, Self::MAXIMUM_MESSAGE_BYTES),
        );
        entry.source_timestamp = call.timestamp.and_then(timestamp);
        entry.source_level = call.kind.clone();
        entry.tag = Some("javascript".into());
        entry.source = LogSource::Javascript;
        entry.javascript = Some(JavaScriptLogDetail::new(call.kind, false, frames(call.stack_trace)));
        Ok(Some(entry))
    }

    /// An entry for `Runtime.exceptionThrown`.
    pub fn exception(params: &str) -> Result<LogEntry, serde_json::Error> {
        let thrown: ExceptionThrown = serde_json::from_str(params)?;
        let details = thrown.exception_details;
        let message = details
            .exception
            .and_then(|exception| exception.description)
            .or(details.text)
            .unwrap_or_else(|| "Uncaught exception".into());
        let mut entry = LogEntry::new(
            bounded(params, Self::MAXIMUM_RAW_BYTES),
            LogSeverity::Error,
            bounded(&message, Self::MAXIMUM_MESSAGE_BYTES),
        );
        entry.source_timestamp = thrown.timestamp.and_then(timestamp);
        entry.source_level = Some("exception".into());
        entry.tag = Some("javascript".into());
        entry.source = LogSource::Javascript;
        entry.javascript = Some(JavaScriptLogDetail::new(None, true, frames(details.stack_trace)));
        Ok(entry)
    }
}

fn severity(kind: Option<&str>) -> LogSeverity {
    match kind {
        Some("error" | "assert") => LogSeverity::Error,
        Some("warning" | "warn") => LogSeverity::Warning,
        Some("debug" | "trace") => LogSeverity::Debug,
        Some(
            "log"
            | "info"
            | "dir"
            | "dirxml"
            | "table"
            | "count"
            | "timeEnd"
            | "startGroup"
            | "startGroupCollapsed"
            | "endGroup"
            | "clear"
            | "profile"
            | "profileEnd",
        ) => LogSeverity::Info,
        _ => LogSeverity::Unknown,
    }
}

fn format_object(object: &RemoteObject) -> String {
    let described = || object.description.clone().unwrap_or_else(|| object.kind.clone());
    match object.kind.as_str() {
        "string" => object.value.as_ref().and_then(string_value).unwrap_or_default(),
        "undefined" => "undefined".into(),
        "number" | "boolean" | "bigint" => object
            .unserializable_value
            .clone()
            .or_else(|| object.value.as_ref().and_then(literal))
            .unwrap_or_else(described),
        "symbol" | "function" => described(),
        _ => {
            if object.subtype.as_deref() == Some("null") {
                return "null".into();
            }
            // An error's description is its message and stack, which is what a reader wants.
            if object.subtype.as_deref() == Some("error")
                && let Some(description) = &object.description
            {
                return description.clone();
            }
            if let Some(preview) = &object.preview {
                return format_preview(preview);
            }
            object.description.clone().or_else(|| object.class_name.clone()).unwrap_or_else(|| object.kind.clone())
        }
    }
}

fn format_preview(preview: &ObjectPreview) -> String {
    let more = if preview.overflow == Some(true) { ", …" } else { "" };
    let properties = preview.properties.as_deref().unwrap_or_default();
    if preview.subtype.as_deref() == Some("array") {
        let items = properties.iter().map(PropertyPreview::shown).collect::<Vec<_>>().join(", ");
        return format!("[{items}{more}]");
    }
    let body = properties
        .iter()
        .map(|property| format!("{}: {}", property.name, property.shown()))
        .collect::<Vec<_>>()
        .join(", ");
    let prefix = preview
        .description
        .as_deref()
        .filter(|description| *description != "Object")
        .map(|description| format!("{description} "))
        .unwrap_or_default();
    format!("{prefix}{{{body}{more}}}")
}

fn string_value(value: &Value) -> Option<String> {
    match value {
        Value::String(text) => Some(text.clone()),
        other => literal(other),
    }
}

/// The JSON `value` of a remote object, kept only as far as a log line needs it.
fn literal(value: &Value) -> Option<String> {
    match value {
        Value::String(text) => Some(text.clone()),
        Value::Number(number) => number.as_f64().map(number_text),
        Value::Bool(flag) => Some(flag.to_string()),
        Value::Null => Some("null".into()),
        Value::Array(_) | Value::Object(_) => None,
    }
}

fn number_text(value: f64) -> String {
    if value.fract() == 0.0 && value.abs() < 1e15 {
        return (value as i64).to_string();
    }
    let magnitude = value.abs();
    if magnitude >= 9_007_199_254_740_992.0 || (magnitude < 1e-4 && magnitude > 0.0) {
        let text = format!("{value:e}");
        if let Some((mantissa, exponent)) = text.split_once('e') {
            let exponent: i32 = exponent.parse().unwrap_or(0);
            let sign = if exponent < 0 { '-' } else { '+' };
            return format!("{mantissa}e{sign}{:02}", exponent.unsigned_abs());
        }
    }
    value.to_string()
}

fn frames(trace: Option<StackTrace>) -> Vec<JavaScriptStackFrame> {
    trace
        .map(|trace| trace.call_frames)
        .unwrap_or_default()
        .into_iter()
        .take(JavaScriptLogDetail::MAXIMUM_FRAMES)
        .map(|frame| {
            JavaScriptStackFrame::new(
                frame.function_name,
                // The full bundle URL stays until Metro symbolicates the frame; see
                // `MetroSymbolicator`.
                frame.url,
                // CDP numbers lines and columns from zero; people read them from one.
                frame.line_number.map(|line| line.saturating_add(1)),
                frame.column_number.map(|column| column.saturating_add(1)),
                false,
            )
        })
        .collect()
}

/// A Metro bundle URL carries a long transform query; the path is what tells frames apart.
/// Metro writes the query as `entry.bundle//&platform=…` (no `?`), so both forms are cut.
pub(crate) fn script_path(url: &str) -> String {
    let Some(parts) = urls::parse(url) else { return url.to_owned() };
    let path = percent_encoding::percent_decode_str(parts.path).decode_utf8_lossy();
    let path = path.split("//&").next().unwrap_or_default();
    if path.is_empty() { url.to_owned() } else { path.to_owned() }
}

fn timestamp(milliseconds: f64) -> Option<String> {
    let since_epoch = Duration::try_from_secs_f64(milliseconds / 1_000.0).ok()?;
    Some(LogSourceMerge::timestamp(UNIX_EPOCH.checked_add(since_epoch)?))
}

fn bounded(text: &str, maximum_bytes: usize) -> String {
    if text.len() <= maximum_bytes {
        return text.to_owned();
    }
    let mut result = String::with_capacity(maximum_bytes);
    for character in text.graphemes(true) {
        if result.len() + character.len() > maximum_bytes - 3 {
            break;
        }
        result.push_str(character);
    }
    result.push('…');
    result
}
