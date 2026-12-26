//! What counts as the same answer: everything except the values that differ between any two runs.

use regex::Regex;
use serde_json::Value;
use std::sync::LazyLock;

static UUID: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new("[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}").expect("a valid pattern")
});
static LOOPBACK: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"127\.0\.0\.1:\d+").expect("a valid pattern"));

/// Replaces ids, ports and clock readings, which no two daemons share.
pub fn normalized(value: &Value) -> Value {
    match value {
        Value::String(text) => {
            let text = UUID.replace_all(text, "<uuid>");
            Value::String(LOOPBACK.replace_all(&text, "127.0.0.1:<port>").into_owned())
        }
        Value::Array(values) => Value::Array(values.iter().map(normalized).collect()),
        Value::Object(fields) => Value::Object(
            fields
                .iter()
                .map(|(key, value)| {
                    // Opaque to a client, or the identity of one installation.
                    let own = key.ends_with("MonotonicNanoseconds")
                        || ["revision", "epoch", "fingerprint"].contains(&key.as_str());
                    let value =
                        if own && !value.is_null() { Value::String(format!("<{key}>")) } else { normalized(value) };
                    (key.clone(), value)
                })
                .collect(),
        ),
        other => other.clone(),
    }
}

/// Where two values differ, as `path: reference != candidate`.
pub fn differences(reference: &Value, candidate: &Value) -> Vec<String> {
    let mut found = Vec::new();
    collect("$", reference, candidate, &mut found);
    found
}

fn collect(path: &str, reference: &Value, candidate: &Value, found: &mut Vec<String>) {
    match (reference, candidate) {
        (Value::Object(left), Value::Object(right)) => {
            for (key, value) in left {
                match right.get(key) {
                    Some(other) => collect(&format!("{path}.{key}"), value, other, found),
                    None => found.push(format!("{path}.{key}: {} != (absent)", short(value))),
                }
            }
            for (key, value) in right.iter().filter(|(key, _)| !left.contains_key(*key)) {
                found.push(format!("{path}.{key}: (absent) != {}", short(value)));
            }
        }
        (Value::Array(left), Value::Array(right)) => {
            if left.len() != right.len() {
                found.push(format!("{path}: {} items != {} items", left.len(), right.len()));
            }
            for (index, (value, other)) in left.iter().zip(right).enumerate() {
                collect(&format!("{path}[{index}]"), value, other, found);
            }
        }
        // The same number may be written `1` or `1.0`.
        _ if reference == candidate || (reference.is_number() && reference.as_f64() == candidate.as_f64()) => {}
        _ => found.push(format!("{path}: {} != {}", short(reference), short(candidate))),
    }
}

fn short(value: &Value) -> String {
    let text = value.to_string();
    if text.chars().count() > 160 { text.chars().take(157).chain("...".chars()).collect() } else { text }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn ids_ports_and_clocks_do_not_count_as_differences() {
        let reference = json!({"id": "corr-11111111-2222-3333-4444-555555555555", "at": "127.0.0.1:1", "observedMonotonicNanoseconds": 5});
        let candidate = json!({"id": "corr-aaaaaaaa-2222-3333-4444-555555555555", "at": "127.0.0.1:2", "observedMonotonicNanoseconds": 9});
        assert_eq!(differences(&normalized(&reference), &normalized(&candidate)), Vec::<String>::new());
    }

    #[test]
    fn a_difference_names_its_path() {
        let reference = json!({"a": [1, {"b": "x"}], "gone": true});
        let candidate = json!({"a": [1.0, {"b": "y"}, 3], "new": null});
        assert_eq!(
            differences(&reference, &candidate),
            [
                "$.a: 2 items != 3 items",
                r#"$.a[1].b: "x" != "y""#,
                "$.gone: true != (absent)",
                "$.new: (absent) != null",
            ]
        );
    }
}
