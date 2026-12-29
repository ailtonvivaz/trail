//! A JSON value as a tool call carries it.

use std::collections::BTreeMap;

use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::Value;

/// The keys of a step or of a tool's arguments, with their values.
pub type ToolCallObject = BTreeMap<String, ToolCallValue>;

/// A JSON value as a tool call carries it: what an MCP client sends, what a batch file holds and what
/// a Scenario's YAML reads as. A whole number is an integer however the JSON wrote it, so `5` and
/// `5.0` are the same.
#[derive(Debug, Clone, PartialEq)]
pub enum ToolCallValue {
    Null,
    Bool(bool),
    Integer(i64),
    /// Positive integers outside the signed range must not pass through a floating-point value.
    Unsigned(u64),
    Number(f64),
    String(String),
    Array(Vec<ToolCallValue>),
    Object(ToolCallObject),
}

impl ToolCallValue {
    /// A short name of the JSON type, for error messages.
    pub(crate) fn type_name(&self) -> &'static str {
        match self {
            Self::Null => "null",
            Self::Bool(_) => "a boolean",
            Self::Integer(_) | Self::Unsigned(_) | Self::Number(_) => "a number",
            Self::String(_) => "text",
            Self::Array(_) => "a list",
            Self::Object(_) => "an object",
        }
    }

    /// Calls `visit` with every string inside, in order (object keys sorted): what `${NAME}` can
    /// appear in.
    pub(crate) fn visit_strings<'a>(&'a self, visit: &mut dyn FnMut(&'a str)) {
        match self {
            Self::String(text) => visit(text),
            Self::Array(values) => values.iter().for_each(|value| value.visit_strings(visit)),
            Self::Object(values) => values.values().for_each(|value| value.visit_strings(visit)),
            Self::Null | Self::Bool(_) | Self::Integer(_) | Self::Unsigned(_) | Self::Number(_) => {}
        }
    }

    /// The same value with `transform` applied to every string inside.
    pub(crate) fn map_strings<E>(&self, transform: &mut dyn FnMut(&str) -> Result<String, E>) -> Result<Self, E> {
        Ok(match self {
            Self::String(text) => Self::String(transform(text)?),
            Self::Array(values) => {
                Self::Array(values.iter().map(|value| value.map_strings(transform)).collect::<Result<_, _>>()?)
            }
            Self::Object(values) => Self::Object(
                values
                    .iter()
                    .map(|(key, value)| Ok((key.clone(), value.map_strings(transform)?)))
                    .collect::<Result<_, E>>()?,
            ),
            other => other.clone(),
        })
    }
}

impl From<&str> for ToolCallValue {
    fn from(text: &str) -> Self {
        Self::String(text.to_owned())
    }
}

impl From<Value> for ToolCallValue {
    fn from(value: Value) -> Self {
        match value {
            Value::Null => Self::Null,
            Value::Bool(flag) => Self::Bool(flag),
            Value::Number(number) => from_number(&number),
            Value::String(text) => Self::String(text),
            Value::Array(values) => Self::Array(values.into_iter().map(Self::from).collect()),
            Value::Object(values) => {
                Self::Object(values.into_iter().map(|(key, value)| (key, Self::from(value))).collect())
            }
        }
    }
}

fn from_number(number: &serde_json::Number) -> ToolCallValue {
    /// The first whole number past an `i64`, exact as an `f64`.
    const LIMIT: f64 = 9_223_372_036_854_775_808.0;
    if let Some(integer) = number.as_i64() {
        return ToolCallValue::Integer(integer);
    }
    if let Some(unsigned) = number.as_u64() {
        return ToolCallValue::Unsigned(unsigned);
    }
    match number.as_f64() {
        Some(value) if value.fract() == 0.0 && (-LIMIT..LIMIT).contains(&value) => ToolCallValue::Integer(value as i64),
        Some(value) => ToolCallValue::Number(value),
        None => ToolCallValue::Null,
    }
}

impl Serialize for ToolCallValue {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self {
            Self::Null => serializer.serialize_unit(),
            Self::Bool(flag) => serializer.serialize_bool(*flag),
            Self::Integer(integer) => serializer.serialize_i64(*integer),
            Self::Unsigned(unsigned) => serializer.serialize_u64(*unsigned),
            Self::Number(number) => serializer.serialize_f64(*number),
            Self::String(text) => serializer.serialize_str(text),
            Self::Array(values) => values.serialize(serializer),
            Self::Object(values) => values.serialize(serializer),
        }
    }
}

impl<'de> Deserialize<'de> for ToolCallValue {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        Value::deserialize(deserializer).map(Self::from)
    }
}
