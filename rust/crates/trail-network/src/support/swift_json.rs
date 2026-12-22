//! JSON written the way Trail's files and size budgets have always been written: object keys in
//! code point order, `/` escaped as `\/`, other control characters as lowercase `\u00xx`, and
//! numbers in their shortest form (`12`, `30.5`, `1e-05`, `1e+16`).
//!
//! A traffic folder written by one Trail build is read by another, and the byte size of an event
//! decides which events a bounded queue keeps, so the bytes are part of the format.

use serde::Serialize;
use serde_json::Value;

/// `value` as compact JSON with sorted keys.
pub(crate) fn to_vec<T: Serialize + ?Sized>(value: &T) -> Result<Vec<u8>, serde_json::Error> {
    let value = serde_json::to_value(value)?;
    let mut output = Vec::with_capacity(256);
    write_value(&mut output, &value);
    Ok(output)
}

/// The byte size of `value` as [`to_vec`] writes it.
pub(crate) fn encoded_len<T: Serialize + ?Sized>(value: &T) -> Result<usize, serde_json::Error> {
    to_vec(value).map(|bytes| bytes.len())
}

fn write_value(output: &mut Vec<u8>, value: &Value) {
    match value {
        Value::Null => output.extend_from_slice(b"null"),
        Value::Bool(true) => output.extend_from_slice(b"true"),
        Value::Bool(false) => output.extend_from_slice(b"false"),
        Value::Number(number) => {
            if let Some(unsigned) = number.as_u64() {
                output.extend_from_slice(unsigned.to_string().as_bytes());
            } else if let Some(signed) = number.as_i64() {
                output.extend_from_slice(signed.to_string().as_bytes());
            } else if let Some(float) = number.as_f64() {
                output.extend_from_slice(format_double(float).as_bytes());
            }
        }
        Value::String(text) => write_string(output, text),
        Value::Array(items) => {
            output.push(b'[');
            for (index, item) in items.iter().enumerate() {
                if index > 0 {
                    output.push(b',');
                }
                write_value(output, item);
            }
            output.push(b']');
        }
        Value::Object(object) => {
            // Sorted here rather than trusting the map's order, which a feature elsewhere in the
            // build can change.
            let mut entries: Vec<(&String, &Value)> = object.iter().collect();
            entries.sort_by(|left, right| left.0.cmp(right.0));
            output.push(b'{');
            for (index, (key, item)) in entries.into_iter().enumerate() {
                if index > 0 {
                    output.push(b',');
                }
                write_string(output, key);
                output.push(b':');
                write_value(output, item);
            }
            output.push(b'}');
        }
    }
}

fn write_string(output: &mut Vec<u8>, text: &str) {
    output.push(b'"');
    for character in text.chars() {
        match character {
            '"' => output.extend_from_slice(b"\\\""),
            '\\' => output.extend_from_slice(b"\\\\"),
            '/' => output.extend_from_slice(b"\\/"),
            '\n' => output.extend_from_slice(b"\\n"),
            '\r' => output.extend_from_slice(b"\\r"),
            '\t' => output.extend_from_slice(b"\\t"),
            '\u{8}' => output.extend_from_slice(b"\\b"),
            '\u{c}' => output.extend_from_slice(b"\\f"),
            control if u32::from(control) < 0x20 => {
                output.extend_from_slice(format!("\\u{:04x}", u32::from(control)).as_bytes());
            }
            other => {
                let mut buffer = [0u8; 4];
                output.extend_from_slice(other.encode_utf8(&mut buffer).as_bytes());
            }
        }
    }
    output.push(b'"');
}

/// The shortest text that reads back as `value`: positional between `1e-4` and `1e16`, with no
/// `.0` on a whole number; scientific outside it, with a signed exponent of at least two digits.
pub(crate) fn format_double(value: f64) -> String {
    if value == 0.0 {
        return if value.is_sign_negative() { "-0".to_owned() } else { "0".to_owned() };
    }
    // `{:e}` gives the shortest round-trip digits: `-1.2345e16`, `5e-324`.
    let scientific = format!("{value:e}");
    let (mantissa, exponent) = scientific.split_once('e').unwrap_or((scientific.as_str(), "0"));
    let exponent: i32 = exponent.parse().unwrap_or(0);
    let (sign, mantissa) = match mantissa.strip_prefix('-') {
        Some(rest) => ("-", rest),
        None => ("", mantissa),
    };
    let digits: String = mantissa.chars().filter(char::is_ascii_digit).collect();
    if (-4..16).contains(&exponent) {
        let point = exponent + 1;
        let body = if point <= 0 {
            format!("0.{}{digits}", "0".repeat(point.unsigned_abs() as usize))
        } else if point as usize >= digits.len() {
            format!("{digits}{}", "0".repeat(point as usize - digits.len()))
        } else {
            let (whole, fraction) = digits.split_at(point as usize);
            format!("{whole}.{fraction}")
        };
        format!("{sign}{body}")
    } else {
        let exponent_sign = if exponent < 0 { '-' } else { '+' };
        let mantissa = if digits.len() > 1 { format!("{}.{}", &digits[..1], &digits[1..]) } else { digits };
        format!("{sign}{mantissa}e{exponent_sign}{:02}", exponent.unsigned_abs())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn doubles_take_their_shortest_form() {
        let cases: [(f64, &str); 19] = [
            (1.0, "1"),
            (30.5, "30.5"),
            (-1.0, "-1"),
            (0.1, "0.1"),
            (1e-5, "1e-05"),
            (0.0001, "0.0001"),
            (1e16, "1e+16"),
            (1e15, "1000000000000000"),
            (123_456_789.123, "123456789.123"),
            (1e300, "1e+300"),
            (0.000123, "0.000123"),
            (688.000_047_683_715_8, "688.0000476837158"),
            (33.333_333_333_333_336, "33.333333333333336"),
            (-0.0, "-0"),
            (5e-324, "5e-324"),
            (f64::MAX, "1.7976931348623157e+308"),
            (1e20, "1e+20"),
            (12_345_678_901_234_567.0, "1.2345678901234568e+16"),
            (0.300_000_000_000_000_04, "0.30000000000000004"),
        ];
        for (value, expected) in cases {
            assert_eq!(format_double(value), expected, "{value:?}");
        }
    }

    #[test]
    fn keys_sort_by_code_point_and_strings_escape_slashes() {
        let value = json!({"b": 1, "B": 2, "_a": 3, "a": "x/y", "item10": 4, "item9": 5, "é": 6});
        assert_eq!(
            String::from_utf8(to_vec(&value).unwrap()).unwrap(),
            r#"{"B":2,"_a":3,"a":"x\/y","b":1,"item10":4,"item9":5,"é":6}"#
        );
        let text = json!([
            "q\"uote",
            "back\\slash",
            "tab\tnl\ncr\r",
            "\u{7f}del",
            "\u{1}ctl",
            "\u{1f}\u{1b}",
            "\u{8}\u{c}",
            "😀"
        ]);
        assert_eq!(
            String::from_utf8(to_vec(&text).unwrap()).unwrap(),
            "[\"q\\\"uote\",\"back\\\\slash\",\"tab\\tnl\\ncr\\r\",\"\u{7f}del\",\"\\u0001ctl\",\"\\u001f\\u001b\",\"\\b\\f\",\"😀\"]"
        );
        assert_eq!(to_vec(&json!([0, u64::MAX, -3])).unwrap(), b"[0,18446744073709551615,-3]");
    }
}
