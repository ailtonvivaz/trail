//! JSON written the way remote access and network sharing have always written their files:
//! compact, object keys in code point order, `/` escaped as `\/`, and numbers in their shortest
//! form (`12`, `30.5`, `788000000`).

use serde::Serialize;
use serde_json::Value;

/// `value` as compact JSON with sorted keys.
pub(crate) fn to_vec<T: Serialize + ?Sized>(value: &T) -> Result<Vec<u8>, serde_json::Error> {
    let value = serde_json::to_value(value)?;
    let mut output = Vec::with_capacity(256);
    write_value(&mut output, &value);
    Ok(output)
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
            '\u{08}' => output.extend_from_slice(b"\\b"),
            '\u{0C}' => output.extend_from_slice(b"\\f"),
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

/// The shortest text that reads back as `value`; a whole number has no fraction. The files
/// keep dates and ports, never a value small or large enough to need an exponent.
fn format_double(value: f64) -> String {
    if !value.is_finite() {
        return "0".to_owned();
    }
    if value == value.trunc() && value.abs() < 1e16 {
        return format!("{}", value as i64);
    }
    format!("{value}")
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn keys_are_sorted_slashes_escaped_and_whole_numbers_plain() {
        let value = json!({"b": "a/b", "a": 788000000.0, "c": 30.5, "d": [1, null, true]});
        assert_eq!(
            String::from_utf8(to_vec(&value).unwrap()).unwrap(),
            r#"{"a":788000000,"b":"a\/b","c":30.5,"d":[1,null,true]}"#
        );
    }
}
