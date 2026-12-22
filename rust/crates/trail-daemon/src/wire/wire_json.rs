//! JSON as the daemon writes it: object keys in byte order, `/` written `\/`, a number with no
//! fraction written as an integer, and the exponent of a very small or very large number written
//! with its sign and at least two digits (`1e-05`, `1e+16`). Pretty output indents by two spaces,
//! puts ` : ` between a key and its value and writes an empty array or object on three lines.

use serde::Serialize;
use serde_json::Value;

/// `value` as compact JSON.
pub(crate) fn wire_json<T: Serialize + ?Sized>(value: &T) -> serde_json::Result<String> {
    let value = serde_json::to_value(value)?;
    let mut out = String::new();
    write_value(&mut out, &value, None);
    Ok(out)
}

/// `value` as indented JSON.
pub(crate) fn wire_json_pretty<T: Serialize + ?Sized>(value: &T) -> serde_json::Result<String> {
    let value = serde_json::to_value(value)?;
    let mut out = String::new();
    write_value(&mut out, &value, Some(0));
    Ok(out)
}

/// A JSON string literal for `text`, written as [`wire_json`] writes strings.
#[cfg(test)]
pub(crate) fn json_string(text: &str) -> String {
    let mut out = String::new();
    write_string(&mut out, text);
    out
}

fn write_value(out: &mut String, value: &Value, indent: Option<usize>) {
    match value {
        Value::Null => out.push_str("null"),
        Value::Bool(flag) => out.push_str(if *flag { "true" } else { "false" }),
        Value::Number(number) => write_number(out, number),
        Value::String(text) => write_string(out, text),
        Value::Array(items) => {
            out.push('[');
            match indent {
                None => {
                    for (index, item) in items.iter().enumerate() {
                        if index > 0 {
                            out.push(',');
                        }
                        write_value(out, item, None);
                    }
                }
                Some(level) => {
                    out.push('\n');
                    for (index, item) in items.iter().enumerate() {
                        if index > 0 {
                            out.push_str(",\n");
                        }
                        push_indent(out, level + 1);
                        write_value(out, item, Some(level + 1));
                    }
                    out.push('\n');
                    push_indent(out, level);
                }
            }
            out.push(']');
        }
        Value::Object(map) => {
            let mut keys: Vec<&String> = map.keys().collect();
            keys.sort();
            out.push('{');
            match indent {
                None => {
                    for (index, key) in keys.iter().enumerate() {
                        if index > 0 {
                            out.push(',');
                        }
                        write_string(out, key);
                        out.push(':');
                        write_value(out, &map[key.as_str()], None);
                    }
                }
                Some(level) => {
                    out.push('\n');
                    for (index, key) in keys.iter().enumerate() {
                        if index > 0 {
                            out.push_str(",\n");
                        }
                        push_indent(out, level + 1);
                        write_string(out, key);
                        out.push_str(" : ");
                        write_value(out, &map[key.as_str()], Some(level + 1));
                    }
                    out.push('\n');
                    push_indent(out, level);
                }
            }
            out.push('}');
        }
    }
}

fn push_indent(out: &mut String, level: usize) {
    for _ in 0..level {
        out.push_str("  ");
    }
}

fn write_string(out: &mut String, text: &str) {
    out.push('"');
    for character in text.chars() {
        match character {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '/' => out.push_str("\\/"),
            '\u{08}' => out.push_str("\\b"),
            '\u{0C}' => out.push_str("\\f"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            control if (control as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", control as u32)),
            other => out.push(other),
        }
    }
    out.push('"');
}

/// Largest magnitude below which an integral number is written without an exponent.
const POSITIONAL_LIMIT: f64 = 1e16;

fn write_number(out: &mut String, number: &serde_json::Number) {
    if let Some(integer) = number.as_i64() {
        out.push_str(&integer.to_string());
        return;
    }
    if let Some(integer) = number.as_u64() {
        out.push_str(&integer.to_string());
        return;
    }
    let Some(value) = number.as_f64() else {
        out.push_str(&number.to_string());
        return;
    };
    out.push_str(&format_double(value));
}

/// The shortest text that reads back as `value`, positional for decimal exponents from -4 to 15
/// and exponential outside them.
fn format_double(value: f64) -> String {
    if value.fract() == 0.0 && value.abs() < POSITIONAL_LIMIT {
        return format!("{}", value as i64);
    }
    let scientific = format!("{value:e}");
    let Some((mantissa, exponent)) = scientific.split_once('e') else { return scientific };
    let Ok(exponent) = exponent.parse::<i32>() else { return scientific };
    if (-4..16).contains(&exponent) {
        return format!("{value}");
    }
    let sign = if exponent < 0 { '-' } else { '+' };
    format!("{mantissa}e{sign}{:02}", exponent.abs())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn keys_are_in_byte_order_and_slashes_are_escaped() {
        let value =
            json!({"b": 0, "A": 1, "a": 2, "B": 3, "_x": 4, "a2": 6, "a10": 7, "aB": 8, "ab": 9, "url": "http://a/b"});
        assert_eq!(
            wire_json(&value).unwrap(),
            r#"{"A":1,"B":3,"_x":4,"a":2,"a10":7,"a2":6,"aB":8,"ab":9,"b":0,"url":"http:\/\/a\/b"}"#
        );
    }

    #[test]
    fn control_characters_are_escaped_and_the_rest_is_kept() {
        let text = "\u{08}\u{0C}\n\r\t\u{1F}\u{1B}\u{2028}\u{7F}é\"\\";
        assert_eq!(json_string(text), "\"\\b\\f\\n\\r\\t\\u001f\\u001b\u{2028}\u{7F}é\\\"\\\\\"");
    }

    #[test]
    fn numbers_are_written_like_the_reference_encoder() {
        let value = json!([
            0.0001,
            0.00001,
            1e15,
            1e16,
            123456789012345680.0,
            0.30000000000000004,
            1.5e300,
            -2.5e-10,
            3.0,
            5e-324,
            0.1
        ]);
        assert_eq!(
            wire_json(&value).unwrap(),
            "[0.0001,1e-05,1000000000000000,1e+16,1.2345678901234568e+17,0.30000000000000004,1.5e+300,-2.5e-10,3,5e-324,0.1]"
        );
    }

    #[test]
    fn pretty_output_matches_the_reference_layout() {
        let value = json!({"zeta": {"a": [1, 2], "b": {"k": 1}}, "empty": [], "emptyObject": {}});
        assert_eq!(
            wire_json_pretty(&value).unwrap(),
            "{\n  \"empty\" : [\n\n  ],\n  \"emptyObject\" : {\n\n  },\n  \"zeta\" : {\n    \"a\" : [\n      1,\n      2\n    ],\n    \"b\" : {\n      \"k\" : 1\n    }\n  }\n}"
        );
    }
}
