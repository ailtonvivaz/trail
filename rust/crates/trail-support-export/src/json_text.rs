//! The JSON text of the archive's files: two spaces, sorted keys, `"key" : value`, and slashes as
//! they are.

use serde_json::Value;

pub(crate) fn pretty_json(value: &Value) -> String {
    let mut text = String::new();
    write(value, 0, &mut text);
    text
}

fn write(value: &Value, depth: usize, text: &mut String) {
    match value {
        Value::Array(items) => {
            text.push('[');
            write_entries(items.iter().map(|item| (None, item)), depth, text);
            text.push(']');
        }
        Value::Object(entries) => {
            let mut sorted: Vec<(&String, &Value)> = entries.iter().collect();
            sorted.sort_by(|left, right| left.0.cmp(right.0));
            text.push('{');
            write_entries(sorted.into_iter().map(|(key, value)| (Some(key), value)), depth, text);
            text.push('}');
        }
        scalar => text.push_str(&scalar.to_string()),
    }
}

fn write_entries<'a>(entries: impl Iterator<Item = (Option<&'a String>, &'a Value)>, depth: usize, text: &mut String) {
    let mut empty = true;
    for (key, value) in entries {
        if !empty {
            text.push(',');
        }
        empty = false;
        text.push('\n');
        indent(depth + 1, text);
        if let Some(key) = key {
            text.push_str(&Value::from(key.as_str()).to_string());
            text.push_str(" : ");
        }
        write(value, depth + 1, text);
    }
    // An empty container keeps a blank line between its brackets.
    if empty {
        text.push('\n');
    }
    text.push('\n');
    indent(depth, text);
}

fn indent(depth: usize, text: &mut String) {
    for _ in 0..depth {
        text.push_str("  ");
    }
}
