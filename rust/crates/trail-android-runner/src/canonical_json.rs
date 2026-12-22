//! The Runner channel's JSON: compact, object keys sorted, `/` not escaped, and an integral number
//! written without a fraction. The handshake is signed over these bytes, so the Runner must rebuild
//! exactly the same ones.

use std::fmt::Write as _;

use serde::Serialize;
use serde_json::{Number, Value};

pub(crate) fn to_vec<T: Serialize + ?Sized>(value: &T) -> Result<Vec<u8>, serde_json::Error> {
    let value = serde_json::to_value(value)?;
    let mut output = String::new();
    write_value(&mut output, &value);
    Ok(output.into_bytes())
}

fn write_value(output: &mut String, value: &Value) {
    match value {
        Value::Null => output.push_str("null"),
        Value::Bool(value) => output.push_str(if *value { "true" } else { "false" }),
        Value::Number(number) => write_number(output, number),
        Value::String(text) => write_string(output, text),
        Value::Array(items) => {
            output.push('[');
            for (index, item) in items.iter().enumerate() {
                if index > 0 {
                    output.push(',');
                }
                write_value(output, item);
            }
            output.push(']');
        }
        Value::Object(fields) => {
            // Sorted here: the map's own order depends on features another crate may turn on.
            let mut keys: Vec<&String> = fields.keys().collect();
            keys.sort();
            output.push('{');
            for (index, key) in keys.into_iter().enumerate() {
                if index > 0 {
                    output.push(',');
                }
                write_string(output, key);
                output.push(':');
                write_value(output, &fields[key]);
            }
            output.push('}');
        }
    }
}

fn write_string(output: &mut String, text: &str) {
    output.push('"');
    for character in text.chars() {
        match character {
            '"' => output.push_str("\\\""),
            '\\' => output.push_str("\\\\"),
            '\u{8}' => output.push_str("\\b"),
            '\u{c}' => output.push_str("\\f"),
            '\n' => output.push_str("\\n"),
            '\r' => output.push_str("\\r"),
            '\t' => output.push_str("\\t"),
            control if control < '\u{20}' => {
                // Writing to a String cannot fail.
                let _ = write!(output, "\\u{:04x}", u32::from(control));
            }
            other => output.push(other),
        }
    }
    output.push('"');
}

/// Integers as they are; a double in its shortest form, without `.0`, in exponential notation below
/// 1e-4 and above 2^53, with a signed exponent of at least two digits.
fn write_number(output: &mut String, number: &Number) {
    let Some(value) = number.as_f64().filter(|_| number.is_f64()) else {
        output.push_str(&number.to_string());
        return;
    };
    let magnitude = value.abs();
    if value != 0.0 && !(1e-4..=9_007_199_254_740_992.0).contains(&magnitude) {
        let text = format!("{value:e}");
        match text.split_once('e') {
            Some((digits, exponent)) => {
                let (sign, exponent) = match exponent.strip_prefix('-') {
                    Some(exponent) => ('-', exponent),
                    None => ('+', exponent),
                };
                let _ = write!(output, "{digits}e{sign}{exponent:0>2}");
            }
            None => output.push_str(&text),
        }
        return;
    }
    let _ = write!(output, "{value}");
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn encoded(value: Value) -> String {
        String::from_utf8(to_vec(&value).unwrap()).unwrap()
    }

    #[test]
    fn keys_are_sorted_at_every_level_and_nothing_is_spaced() {
        assert_eq!(
            encoded(json!({"b": [1, {"z": null, "a": true}], "a": {"minor": 2, "major": 0}, "B": false})),
            r#"{"B":false,"a":{"major":0,"minor":2},"b":[1,{"a":true,"z":null}]}"#
        );
    }

    #[test]
    fn strings_keep_slashes_and_non_ascii_and_escape_controls() {
        assert_eq!(
            encoded(json!("a/b \"c\" \\ \u{8}\u{c}\n\r\t\u{1}\u{1f}\u{7f} é 😀")),
            "\"a/b \\\"c\\\" \\\\ \\b\\f\\n\\r\\t\\u0001\\u001f\u{7f} é 😀\""
        );
    }

    #[test]
    fn numbers_have_one_spelling() {
        assert_eq!(
            encoded(json!([0, -3, u64::MAX, 1.0, -0.0, 0.5, 0.1, 100.0, 1e-4, 1e-5, 1.5e-7, 1e16])),
            "[0,-3,18446744073709551615,1,-0,0.5,0.1,100,0.0001,1e-05,1.5e-07,1e+16]"
        );
    }
}
