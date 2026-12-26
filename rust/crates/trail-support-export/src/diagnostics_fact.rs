//! One fact of a release diagnostics archive, as a tree.
//!
//! A release archive carries only Trail, and the guarantee is the type, not a filter: a leaf is a
//! number, a flag or a [`LogValue`], whose only constructors are the log's privacy gate (a closed
//! enum's name, a literal, a checked id or version, a hash). Keys are written in the source. There
//! is no way to put a `String` into the tree as it is.

use serde_json::{Map, Value};
use trail_logging::LogValue;

use crate::json_text::pretty_json;

pub(crate) enum DiagnosticsFact {
    Number(i64),
    Flag(bool),
    /// The only way text enters: through the log's type gate.
    Text(LogValue),
    List(Vec<DiagnosticsFact>),
    Object(Vec<(&'static str, DiagnosticsFact)>),
    /// Left out: a key whose value is absent is not written.
    Absent,
}

impl DiagnosticsFact {
    pub(crate) fn literal(text: &'static str) -> Self {
        Self::Text(LogValue::public(text))
    }

    /// `text` when it is one of `allowed`, written as that literal; `other` otherwise.
    pub(crate) fn one_of(text: Option<&str>, allowed: &[&'static str]) -> Self {
        match text {
            Some(text) => Self::literal(allowed.iter().copied().find(|allowed| *allowed == text).unwrap_or("other")),
            None => Self::Absent,
        }
    }

    /// A closed enum, by the name its `as_str` gives.
    pub(crate) fn value(name: Option<&'static str>) -> Self {
        name.map_or(Self::Absent, Self::literal)
    }

    /// An id held as text: kept when it has one of Trail's id shapes, hashed otherwise.
    pub(crate) fn id(text: Option<&str>) -> Self {
        text.map_or(Self::Absent, |text| Self::Text(LogValue::id(text)))
    }

    /// A version or build number: kept when it has a version's shape, `<not-a-version>` otherwise.
    pub(crate) fn version(text: Option<&str>) -> Self {
        text.map_or(Self::Absent, |text| Self::Text(LogValue::version(text)))
    }

    pub(crate) fn integer<T: TryInto<i64>>(value: Option<T>) -> Self {
        // Only unsigned values can fail to fit, so the clamp is to the top.
        value.map_or(Self::Absent, |value| Self::Number(value.try_into().unwrap_or(i64::MAX)))
    }

    pub(crate) fn flag_if_present(value: Option<bool>) -> Self {
        value.map_or(Self::Absent, Self::Flag)
    }

    /// Pretty, with sorted keys: one archive reads like the next.
    pub(crate) fn json(&self) -> Vec<u8> {
        let mut text = pretty_json(&self.value_tree().unwrap_or(Value::Null));
        text.push('\n');
        text.into_bytes()
    }

    fn value_tree(&self) -> Option<Value> {
        Some(match self {
            Self::Number(value) => Value::from(*value),
            Self::Flag(value) => Value::from(*value),
            Self::Text(value) => Value::from(value.as_str()),
            Self::List(items) => {
                Value::Array(items.iter().map(|item| item.value_tree().unwrap_or(Value::Null)).collect())
            }
            Self::Object(entries) => Value::Object(
                entries
                    .iter()
                    .filter_map(|(key, value)| Some(((*key).to_owned(), value.value_tree()?)))
                    .collect::<Map<_, _>>(),
            ),
            Self::Absent => return None,
        })
    }
}

/// A whole number, when `value` is one and fits.
pub(crate) fn integer(value: &Value) -> Option<i64> {
    if let Some(value) = value.as_i64() {
        return Some(value);
    }
    let number = value.as_f64()?;
    (number.trunc() == number && (-9.2e18..=9.2e18).contains(&number)).then_some(number as i64)
}

#[cfg(test)]
mod tests {
    use trail_logging::LogValue;

    use super::DiagnosticsFact as Fact;

    #[test]
    fn a_fact_tree_writes_sorted_json_and_leaves_absent_values_out() {
        let fact = Fact::Object(vec![
            ("b", Fact::Number(1)),
            ("a", Fact::Absent),
            ("c", Fact::List(vec![Fact::Flag(true), Fact::Text(LogValue::public("x")), Fact::Absent])),
            ("d", Fact::Object(vec![("e", Fact::Absent), ("f", Fact::one_of(Some("AcmeBank"), &["iOS"]))])),
        ]);
        let text = String::from_utf8(fact.json()).unwrap();
        assert_eq!(
            text,
            "{\n  \"b\" : 1,\n  \"c\" : [\n    true,\n    \"x\",\n    null\n  ],\n  \"d\" : {\n    \"f\" : \"other\"\n  }\n}\n"
        );
    }
}
