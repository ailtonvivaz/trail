//! UserDefaults values as the flat list of entries the tool shows.

use std::time::SystemTime;

use time::OffsetDateTime;
use time::format_description::well_known::Rfc3339;
use trail_diagnostics::{AppDataEntry, AppDataLimits};
use trail_logging::LogValue;

use super::{LOG, truncate_app_data_text};

/// Dictionaries become dotted keys, in key order, up to the bound of a group.
pub(super) fn flatten(value: &plist::Value, prefix: &str, entries: &mut Vec<AppDataEntry>, truncated: &mut bool) {
    if entries.len() >= AppDataLimits::MAXIMUM_ENTRIES_PER_GROUP {
        *truncated = true;
        return;
    }
    if let plist::Value::Dictionary(dictionary) = value {
        let mut keys: Vec<&String> = dictionary.keys().collect();
        keys.sort();
        for key in keys {
            let Some(nested) = dictionary.get(key) else { continue };
            let path = if prefix.is_empty() { key.clone() } else { format!("{prefix}.{key}") };
            flatten(nested, &path, entries, truncated);
        }
        return;
    }
    let (rendered, value_type) = display(value);
    let (value, cut) = truncate_app_data_text(&rendered);
    entries.push(AppDataEntry {
        key: prefix.to_owned(),
        value,
        value_type: Some(value_type.to_owned()),
        truncated: cut,
    });
    *truncated |= cut;
}

/// The text and the type of a value. A number that is exactly 0 or 1 reads as a boolean.
fn display(value: &plist::Value) -> (String, &'static str) {
    if let Some(flag) = as_flag(value) {
        return (flag.to_string(), "boolean");
    }
    match value {
        plist::Value::String(text) => (text.clone(), "string"),
        plist::Value::Date(date) => (iso8601((*date).into()), "date"),
        plist::Value::Data(data) => (data_preview(data), "data"),
        plist::Value::Array(values) => {
            let mut json = String::new();
            for (index, value) in values.iter().enumerate() {
                json.push(if index == 0 { '[' } else { ',' });
                write_json(value, &mut json);
            }
            if values.is_empty() {
                json.push('[');
            }
            json.push(']');
            (json, "array")
        }
        plist::Value::Integer(number) => (number.to_string(), "number"),
        plist::Value::Real(number) => (general_double(*number), "number"),
        plist::Value::Uid(uid) => (format!("<CFKeyedArchiverUID>{{value = {}}}", uid.get()), "__NSCFType"),
        other => {
            LOG.debug("Unknown UserDefaults value", &[("value", LogValue::private(format_args!("{other:?}")))]);
            (format!("{other:?}"), "unknown")
        }
    }
}

fn as_flag(value: &plist::Value) -> Option<bool> {
    match value {
        plist::Value::Boolean(flag) => Some(*flag),
        plist::Value::Integer(number) => match number.as_signed() {
            Some(0) => Some(false),
            Some(1) => Some(true),
            _ => None,
        },
        plist::Value::Real(number) if *number == 0.0 => Some(false),
        plist::Value::Real(number) if *number == 1.0 => Some(true),
        _ => None,
    }
}

fn data_preview(data: &[u8]) -> String {
    let preview: String = data.iter().take(24).map(|byte| format!("{byte:02x}")).collect();
    let more = if data.len() > 24 { "…" } else { "" };
    format!("<data 0x{preview}{more} ({} bytes)>", data.len())
}

fn iso8601(date: SystemTime) -> String {
    let date = OffsetDateTime::from(date);
    let whole = date.replace_nanosecond(0).unwrap_or(date);
    whole.format(&Rfc3339).unwrap_or_else(|error| {
        LOG.debug("Could not format a UserDefaults date", &[("cause", LogValue::error(&error))]);
        whole.to_string()
    })
}

/// JSON with sorted keys and escaped slashes.
fn write_json(value: &plist::Value, output: &mut String) {
    let text = |text: &str, output: &mut String| {
        output.push_str(&serde_json::Value::from(text).to_string().replace('/', "\\/"));
    };
    match value {
        plist::Value::Boolean(flag) => output.push_str(&flag.to_string()),
        plist::Value::Integer(number) => output.push_str(&number.to_string()),
        plist::Value::Real(number) => output.push_str(&json_number(*number)),
        plist::Value::String(string) => text(string, output),
        plist::Value::Date(date) => text(&iso8601((*date).into()), output),
        plist::Value::Data(data) => text(&data_preview(data), output),
        plist::Value::Array(values) => {
            output.push('[');
            for (index, value) in values.iter().enumerate() {
                if index > 0 {
                    output.push(',');
                }
                write_json(value, output);
            }
            output.push(']');
        }
        plist::Value::Dictionary(dictionary) => {
            let mut keys: Vec<&String> = dictionary.keys().collect();
            keys.sort();
            output.push('{');
            for (index, key) in keys.into_iter().enumerate() {
                if index > 0 {
                    output.push(',');
                }
                text(key, output);
                output.push(':');
                if let Some(value) = dictionary.get(key) {
                    write_json(value, output);
                }
            }
            output.push('}');
        }
        other => text(&format!("{other:?}"), output),
    }
}

pub(super) fn json_number(number: f64) -> String {
    let text = shortest_double(number);
    text.strip_suffix(".0").map(str::to_owned).unwrap_or(text)
}

/// The shortest text that reads back as `number`: `1.0`, `1e-07`, `1e+20`.
pub(super) fn shortest_double(number: f64) -> String {
    if !number.is_finite() {
        return if number.is_nan() { "nan".to_owned() } else { format!("{number}") };
    }
    let scientific = format!("{number:e}");
    let exponent: i32 = scientific.split_once('e').and_then(|(_, exponent)| exponent.parse().ok()).unwrap_or(0);
    if number != 0.0 && (exponent < -4 || number.abs() > 9_007_199_254_740_992.0) {
        return with_signed_exponent(&scientific);
    }
    let fixed = format!("{number}");
    if fixed.contains('.') { fixed } else { format!("{fixed}.0") }
}

/// `%.16g`, how a number object spells a double.
fn general_double(number: f64) -> String {
    if !number.is_finite() {
        return if number.is_nan() { "nan".to_owned() } else { format!("{number}") };
    }
    let scientific = format!("{number:.15e}");
    let Some((mantissa, exponent)) = scientific.split_once('e') else { return scientific };
    let exponent: i32 = exponent.parse().unwrap_or(0);
    let trimmed = |text: &str| {
        if text.contains('.') { text.trim_end_matches('0').trim_end_matches('.').to_owned() } else { text.to_owned() }
    };
    if !(-4..16).contains(&exponent) {
        return with_signed_exponent(&format!("{}e{exponent}", trimmed(mantissa)));
    }
    let decimals = usize::try_from(15 - exponent).unwrap_or(0);
    trimmed(&format!("{number:.decimals$}"))
}

/// `1e-7` as `1e-07`.
fn with_signed_exponent(scientific: &str) -> String {
    let Some((mantissa, exponent)) = scientific.split_once('e') else { return scientific.to_owned() };
    let exponent: i32 = exponent.parse().unwrap_or(0);
    let sign = if exponent < 0 { '-' } else { '+' };
    format!("{mantissa}e{sign}{:02}", exponent.unsigned_abs())
}
