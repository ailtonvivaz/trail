//! JSON written the way Trail's files and size budgets have always been written: object keys in
//! code point order, `/` escaped as `\/`, other control characters as lowercase `\u00xx`, and
//! numbers in their shortest form (`12`, `30.5`, `1e-05`, `1e+16`).
//!
//! A traffic folder written by one Trail build is read by another, and the byte size of an event
//! decides which events a bounded queue keeps, so the bytes are part of the format.

use serde::Serialize;
use serde_json::Value;
use trail_base::shortest_decimal;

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
                output.extend_from_slice(shortest_decimal(float).as_bytes());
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

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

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
