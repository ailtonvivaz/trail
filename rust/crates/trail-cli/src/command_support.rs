//! What several commands do the same way.

use std::path::{Component, Path, PathBuf};

use trail_api as api;

use serde_json::Value;
use trail_base::TrailErrorDetail;
use trail_client::{
    ClientIdentityDetector, TrailClientError, TrailClientErrorCode, TrailClientResult, session_device_selector,
};

use trail_client_models::Timestamp;

use crate::environment::CommandEnvironment;
use crate::invocation::CommandFailure;
use crate::trail_brief_descriptions::raw;

/// The selector of the device a command acts on: `--device`, else the session's default.
pub(crate) fn select_device(explicit: Option<&str>, environment: &dyn CommandEnvironment) -> TrailClientResult<String> {
    if environment
        .variable("TRAIL_SESSION_ID")
        .is_some_and(|session| !ClientIdentityDetector::is_valid_session_id(&session))
    {
        return Err(TrailClientError::new(
            TrailClientErrorCode::InvalidArgument,
            "TRAIL_SESSION_ID must contain 1–64 ASCII letters, digits, dots, underscores or hyphens.",
        ));
    }
    session_device_selector(
        explicit,
        environment.variable("TRAIL_DEVICE").as_deref(),
        environment.client_instance_id().as_deref(),
        "--device",
    )
}

/// The refusal of an effect the person has not said yes to.
pub(crate) fn confirmation_required(message: &str, effect: &str, summary: impl Into<String>) -> TrailClientError {
    let mut error = TrailClientError::new(TrailClientErrorCode::ConfirmationRequired, message);
    error.details = vec![TrailErrorDetail::new("effect", effect), TrailErrorDetail::new("summary", summary.into())];
    error
}

/// The shortest text that reads back as the same number, always with a fraction.
pub(crate) fn swift_double(value: f64) -> String {
    if value.is_nan() {
        return "nan".to_owned();
    }
    format!("{value:?}")
}

/// A number as a person reads it: no trailing `.0`.
pub(crate) fn plain_number(value: f64) -> String {
    let text = swift_double(value);
    text.strip_suffix(".0").map_or_else(|| text.clone(), str::to_owned)
}

/// `path` made absolute against the current directory, with `.` and `..` resolved.
pub(crate) fn standardized_path(path: &str, current_directory: &Path) -> PathBuf {
    let mut candidate = PathBuf::new();
    for component in current_directory.join(path).components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                candidate.pop();
            }
            other => candidate.push(other),
        }
    }
    candidate
}

/// Whether `value` is an absolute URL: it starts with a scheme.
pub(crate) fn has_url_scheme(value: &str) -> bool {
    value.split_once(':').is_some_and(|(scheme, _)| {
        scheme.starts_with(|first: char| first.is_ascii_alphabetic())
            && scheme.bytes().all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'+' | b'-' | b'.'))
    })
}

/// A size in decimal units: whole kilobytes, one decimal for megabytes, two from gigabytes on.
/// `kilobyte` is the unit's spelling (`kB` or `KB`).
pub(crate) fn file_byte_count(bytes: i64, kilobyte: &str) -> String {
    if bytes == 0 {
        return format!("Zero {kilobyte}");
    }
    if bytes.unsigned_abs() < 1_000 {
        return format!("{bytes} {}", if bytes.unsigned_abs() == 1 { "byte" } else { "bytes" });
    }
    let units = [(kilobyte, 0), ("MB", 1), ("GB", 2), ("TB", 2), ("PB", 2)];
    let mut value = bytes as f64 / 1_000.0;
    let mut index = 0;
    while index + 1 < units.len() {
        let scale = 10_f64.powi(units[index].1);
        if (value.abs() * scale).round() / scale < 1_000.0 {
            break;
        }
        value /= 1_000.0;
        index += 1;
    }
    let (unit, decimals) = units[index];
    let mut number = format!("{value:.0$}", usize::try_from(decimals).unwrap_or_default());
    if number.contains('.') {
        number = number.trim_end_matches('0').trim_end_matches('.').to_owned();
    }
    format!("{number} {unit}")
}

/// An instant in this computer's time zone, as `Jan 2, 2026 at 3:04 PM`.
pub(crate) fn local_date_time_text(at: Timestamp) -> String {
    chrono::DateTime::from_timestamp(at.0.unix_timestamp(), 0).map_or_else(
        || at.to_string(),
        |instant| instant.with_timezone(&chrono::Local).format("%b %-d, %Y at %-I:%M\u{202F}%p").to_string(),
    )
}

/// A refusal of the values given, printed as plain text before the command starts: no envelope.
pub(crate) fn refused_before_running(environment: &dyn CommandEnvironment, error: &TrailClientError) -> CommandFailure {
    environment.write_standard_error(&format!("Error: {}: {}\n", error.code.as_str(), error.message));
    CommandFailure::FAILED
}

/// JSON as the files a command writes are laid out: two spaces, sorted keys, `"key" : value`,
/// escaped slashes, and a blank line inside an empty container.
pub(crate) fn pretty_file_json(value: &Value) -> String {
    let mut text = String::new();
    write_pretty(value, 0, &mut text);
    text
}

fn write_pretty(value: &Value, depth: usize, text: &mut String) {
    let quoted = |name: &str| Value::from(name).to_string().replace('/', "\\/");
    let (open, close, entries): (char, char, Vec<(Option<String>, &Value)>) = match value {
        Value::Array(items) => ('[', ']', items.iter().map(|item| (None, item)).collect()),
        Value::Object(members) => {
            let mut sorted: Vec<(&String, &Value)> = members.iter().collect();
            sorted.sort_by(|left, right| left.0.cmp(right.0));
            ('{', '}', sorted.into_iter().map(|(key, value)| (Some(quoted(key)), value)).collect())
        }
        Value::String(name) => return text.push_str(&quoted(name)),
        scalar => return text.push_str(&scalar.to_string()),
    };
    text.push(open);
    if entries.is_empty() {
        text.push('\n');
    }
    for (index, (key, entry)) in entries.iter().enumerate() {
        if index > 0 {
            text.push(',');
        }
        text.push('\n');
        text.push_str(&"  ".repeat(depth + 1));
        if let Some(key) = key {
            text.push_str(key);
            text.push_str(" : ");
        }
        write_pretty(entry, depth + 1, text);
    }
    text.push('\n');
    text.push_str(&"  ".repeat(depth));
    text.push(close);
}

/// ` [heading checked]`: only positive observations are printed.
pub(crate) fn semantic_flags_description(
    heading: Option<bool>,
    checkable: Option<bool>,
    checked: Option<bool>,
) -> String {
    let mut tags = Vec::new();
    if heading == Some(true) {
        tags.push("heading");
    }
    if checkable == Some(true) {
        tags.push(match checked {
            Some(true) => "checked",
            Some(false) => "unchecked",
            None => "checkable",
        });
    }
    if tags.is_empty() { String::new() } else { format!(" [{}]", tags.join(" ")) }
}

/// A client error that names the one value it is about.
pub(crate) fn field_error(
    code: trail_client::TrailClientErrorCode,
    message: impl Into<String>,
    key: &str,
    value: &str,
) -> trail_client::TrailClientError {
    let mut error = trail_client::TrailClientError::new(code, message);
    error.details = vec![TrailErrorDetail::new(key, value)];
    error
}

/// `2026-01-02T03:04:05Z`.
pub(crate) fn internet_date_time_text(at: Timestamp) -> String {
    chrono::DateTime::from_timestamp(at.0.unix_timestamp(), 0)
        .map_or_else(|| at.to_string(), |instant| instant.format("%Y-%m-%dT%H:%M:%SZ").to_string())
}

/// `2026-01-02T03:04:05.000Z`.
pub(crate) fn timestamp_with_milliseconds(at: Timestamp) -> String {
    let whole = at.to_string();
    format!("{}.{:03}Z", whole.trim_end_matches('Z'), at.0.millisecond())
}

/// Where an output file goes: `path` made absolute against the current directory, with `.` and
/// `..` resolved. It must name a file.
pub(crate) fn absolute_output_path(path: &str, current_directory: &Path) -> TrailClientResult<PathBuf> {
    if path.is_empty() {
        let mut error = TrailClientError::new(
            TrailClientErrorCode::InvalidArgument,
            "The screenshot output path must not be empty.",
        );
        error.details = vec![TrailErrorDetail::new("field", "outputPath")];
        return Err(error);
    }
    let names_directory = path.ends_with(std::path::is_separator)
        || matches!(Path::new(path).components().next_back(), Some(Component::ParentDir | Component::CurDir));
    let candidate = standardized_path(path, current_directory);
    if names_directory {
        let mut error = TrailClientError::new(
            TrailClientErrorCode::InvalidArgument,
            "The screenshot output path must identify a file.",
        );
        error.details = vec![TrailErrorDetail::new("outputPath", candidate.display().to_string())];
        return Err(error);
    }
    Ok(candidate)
}

/// Text from the device or app, safe to print: no control, bidi or line-breaking characters.
/// A `literal` text is already a quoted literal (a JSON string): its quotes and backslashes stay.
pub(crate) fn terminal_safe_log_text(value: &str, literal: bool) -> String {
    let mut escaped = String::new();
    for scalar in value.chars() {
        match scalar {
            '"' if !literal => escaped.push_str("\\\""),
            '\\' if !literal => escaped.push_str("\\\\"),
            '\n' => escaped.push_str("\\n"),
            '\r' => escaped.push_str("\\r"),
            '\t' => escaped.push_str("\\t"),
            '\u{0}'..='\u{1F}' | '\u{7F}'..='\u{9F}' | '\u{2028}'..='\u{202E}' | '\u{2066}'..='\u{2069}' => {
                escaped.push_str(&format!("\\u{{{:X}}}", u32::from(scalar)));
            }
            other => escaped.push(other),
        }
    }
    escaped
}

/// A value as a quoted literal: quotes, backslashes and control characters escaped.
pub(crate) fn quoted_text(value: &str) -> String {
    let parts: Vec<String> = value.split('\0').map(|part| terminal_safe_log_text(part, false)).collect();
    format!("\"{}\"", parts.join("\\0"))
}

/// `"Claude Code" (cli)`, or `cli-… (cli, idle)` for a client without a name.
pub(crate) fn device_driver_label(driver: &api::DeviceDriver) -> String {
    let client = &driver.client;
    let label = match &client.name {
        Some(name) => format!("\"{}\"", terminal_safe_log_text(&raw(name), false)),
        None => raw(&client.instance_id),
    };
    let kind = raw(&client.kind);
    let detail = if driver.active { kind } else { format!("{kind}, idle") };
    format!("{label} ({detail})")
}

/// One line saying who uses a device, the same for `trail observe deviceDrivers` and the device
/// commands.
pub(crate) fn device_drivers_text(drivers: &[api::DeviceDriver]) -> String {
    if drivers.is_empty() {
        return "in use by nobody".to_owned();
    }
    let entries: Vec<String> = drivers.iter().map(device_driver_label).collect();
    format!("in use by {}", entries.join(", "))
}

/// Reads the text file at `path`, as typed, relative to the current directory.
pub(crate) fn read_text_file(
    path: &str,
    environment: &dyn crate::environment::CommandEnvironment,
) -> trail_client::TrailClientResult<String> {
    let resolved = standardized_path(path, &environment.current_directory());
    trail_client::TrailTextFile::read(&resolved, path).map_err(|message| {
        field_error(
            trail_client::TrailClientErrorCode::InvalidArgument,
            message,
            "path",
            &resolved.display().to_string(),
        )
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_positive_observations_are_printed_and_the_check_state_is_named() {
        for (heading, checkable, checked, expected) in [
            (None, None, None, ""),
            (Some(false), Some(false), None, ""),
            (Some(true), Some(false), None, " [heading]"),
            (Some(false), Some(true), Some(true), " [checked]"),
            (None, Some(true), Some(false), " [unchecked]"),
            (None, Some(true), None, " [checkable]"),
            (Some(true), Some(true), Some(true), " [heading checked]"),
        ] {
            assert_eq!(semantic_flags_description(heading, checkable, checked), expected);
        }
    }

    #[test]
    fn relative_output_paths_become_normalized_absolute_paths() {
        let path = absolute_output_path("captures/../screen.png", Path::new("/tmp/trail-cli-working"));
        assert_eq!(path.ok(), Some(PathBuf::from("/tmp/trail-cli-working/screen.png")));
    }
}
