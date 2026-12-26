//! JSON as the documents on disk spell it: keys in plain byte order, integral numbers without a fraction, `"key" : value` when indented and `\/` unless a document
//! says otherwise. Both implementations of a document read either spelling; keeping one makes
//! digests taken over these bytes agree.

use serde::Serialize;
use serde_json::Value;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Layout {
    Compact,
    Pretty,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Slashes {
    Escaped,
    Plain,
}

pub(crate) fn encode(value: &impl Serialize, layout: Layout, slashes: Slashes) -> Result<Vec<u8>, serde_json::Error> {
    let value = serde_json::to_value(value)?;
    let mut text = String::new();
    write_value(&mut text, &value, layout, slashes, 0)?;
    Ok(text.into_bytes())
}

fn write_value(
    text: &mut String,
    value: &Value,
    layout: Layout,
    slashes: Slashes,
    depth: usize,
) -> Result<(), serde_json::Error> {
    match value {
        Value::Null | Value::Bool(_) => text.push_str(&value.to_string()),
        Value::Number(number) => match number.as_f64().filter(|_| number.is_f64()) {
            Some(float) => write_float(text, float),
            None => text.push_str(&number.to_string()),
        },
        Value::String(string) => write_string(text, string, slashes)?,
        Value::Array(items) => {
            write_container(text, ('[', ']'), items.len(), layout, depth, |text, index| {
                write_value(text, &items[index], layout, slashes, depth + 1)
            })?;
        }
        Value::Object(object) => {
            let mut entries: Vec<(&String, &Value)> = object.iter().collect();
            entries.sort_by(|a, b| a.0.cmp(b.0));
            write_container(text, ('{', '}'), entries.len(), layout, depth, |text, index| {
                let (key, value) = entries[index];
                write_string(text, key, slashes)?;
                text.push_str(if layout == Layout::Pretty { " : " } else { ":" });
                write_value(text, value, layout, slashes, depth + 1)
            })?;
        }
    }
    Ok(())
}

fn write_container(
    text: &mut String,
    (open, close): (char, char),
    count: usize,
    layout: Layout,
    depth: usize,
    mut item: impl FnMut(&mut String, usize) -> Result<(), serde_json::Error>,
) -> Result<(), serde_json::Error> {
    let pretty = layout == Layout::Pretty;
    text.push(open);
    if pretty {
        text.push('\n');
    }
    for index in 0..count {
        if index > 0 {
            text.push(',');
            if pretty {
                text.push('\n');
            }
        }
        if pretty {
            indent(text, depth + 1);
        }
        item(text, index)?;
    }
    if pretty {
        text.push('\n');
        indent(text, depth);
    }
    text.push(close);
    Ok(())
}

fn indent(text: &mut String, depth: usize) {
    for _ in 0..depth {
        text.push_str("  ");
    }
}

fn write_float(text: &mut String, value: f64) {
    if value != 0.0 && value.abs() < 1e-4 {
        let formatted = format!("{value:e}");
        let (mantissa, exponent) = formatted.split_once('e').unwrap_or((&formatted, "0"));
        let exponent: i32 = exponent.parse().unwrap_or(0);
        text.push_str(&format!("{mantissa}e-{:02}", exponent.unsigned_abs()));
    } else if value.fract() == 0.0 && value.abs() < 9_007_199_254_740_992.0 {
        text.push_str(&format!("{value:.0}"));
    } else {
        text.push_str(&value.to_string());
    }
}

fn write_string(text: &mut String, string: &str, slashes: Slashes) -> Result<(), serde_json::Error> {
    let quoted = serde_json::to_string(string)?;
    if slashes == Slashes::Escaped {
        text.push_str(&quoted.replace('/', "\\/"));
    } else {
        text.push_str(&quoted);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_indented_document_sorts_keys_and_spells_empty_containers_and_slashes() {
        let value = serde_json::json!({"b10": 1.0, "b9": [], "A": "x/y", "a2": {}, "B": 2});
        let text = String::from_utf8(encode(&value, Layout::Pretty, Slashes::Escaped).unwrap()).unwrap();
        assert_eq!(
            text,
            "{\n  \"A\" : \"x\\/y\",\n  \"B\" : 2,\n  \"a2\" : {\n\n  },\n  \"b10\" : 1,\n  \"b9\" : [\n\n  ]\n}"
        );
        let compact = encode(&value, Layout::Compact, Slashes::Plain).unwrap();
        assert_eq!(compact, br#"{"A":"x/y","B":2,"a2":{},"b10":1,"b9":[]}"#);
    }
}
