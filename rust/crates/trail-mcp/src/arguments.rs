//! Reading the arguments of a tool call.

use std::collections::BTreeSet;

use serde::de::DeserializeOwned;
use serde_json::{Map, Number, Value};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TrailMcpArgumentError {
    pub message: String,
}

impl TrailMcpArgumentError {
    pub fn new(message: impl Into<String>) -> Self {
        Self { message: message.into() }
    }

    pub fn invalid() -> Self {
        Self::new("Tool arguments are invalid.")
    }
}

impl std::fmt::Display for TrailMcpArgumentError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for TrailMcpArgumentError {}

/// The object at `field`, holding only `allowed_keys`.
pub fn object<'a>(
    value: Option<&'a Value>,
    field: &str,
    allowed_keys: &[&str],
) -> Result<&'a Map<String, Value>, TrailMcpArgumentError> {
    let Some(value) = value else {
        return Err(TrailMcpArgumentError::new(format!("Missing required argument: {field}.")));
    };
    let Value::Object(object) = value else {
        return Err(TrailMcpArgumentError::new(format!("Argument {field} must be an object.")));
    };
    reject_unknown_keys(object, allowed_keys, Some(field))?;
    Ok(object)
}

/// Fails for the first key, in order, that is not allowed.
pub fn reject_unknown_keys(
    object: &Map<String, Value>,
    allowed_keys: &[&str],
    path: Option<&str>,
) -> Result<(), TrailMcpArgumentError> {
    let unknown: BTreeSet<&str> = object.keys().map(String::as_str).filter(|key| !allowed_keys.contains(key)).collect();
    match unknown.first() {
        None => Ok(()),
        Some(key) => Err(TrailMcpArgumentError::new(match path {
            Some(path) => format!("Unknown argument: {path}.{key}."),
            None => format!("Unknown argument: {key}."),
        })),
    }
}

/// The arguments as `T`. A key outside `allowed_keys` is refused by its name; anything else that does
/// not fit is one message, because the published schema already says what each argument takes.
pub fn decode<T: DeserializeOwned>(
    arguments: Map<String, Value>,
    allowed_keys: &[&str],
) -> Result<T, TrailMcpArgumentError> {
    reject_unknown_keys(&arguments, allowed_keys, None)?;
    serde_json::from_value(whole_numbers(Value::Object(arguments))).map_err(|_| TrailMcpArgumentError::invalid())
}

/// JSON has one kind of number: `5.0` reads as the integer it is.
fn whole_numbers(value: Value) -> Value {
    match value {
        Value::Number(number) => Value::Number(whole_number(number)),
        Value::Array(values) => Value::Array(values.into_iter().map(whole_numbers).collect()),
        Value::Object(object) => {
            Value::Object(object.into_iter().map(|(key, value)| (key, whole_numbers(value))).collect())
        }
        other => other,
    }
}

fn whole_number(number: Number) -> Number {
    const EXACT: f64 = 9_007_199_254_740_992.0;
    match number.as_f64() {
        Some(double) if number.is_f64() && double.fract() == 0.0 && double.abs() <= EXACT => {
            Number::from(double as i64)
        }
        _ => number,
    }
}
