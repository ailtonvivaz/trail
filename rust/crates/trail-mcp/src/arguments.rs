//! Reading the arguments of a tool call.

use std::collections::BTreeSet;

use serde_json::{Map, Value};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TrailMcpArgumentError {
    pub message: String,
}

impl TrailMcpArgumentError {
    pub fn new(message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
        }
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
        return Err(TrailMcpArgumentError::new(format!(
            "Missing required argument: {field}."
        )));
    };
    let Value::Object(object) = value else {
        return Err(TrailMcpArgumentError::new(format!(
            "Argument {field} must be an object."
        )));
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
    let unknown: BTreeSet<&str> = object
        .keys()
        .map(String::as_str)
        .filter(|key| !allowed_keys.contains(key))
        .collect();
    match unknown.first() {
        None => Ok(()),
        Some(key) => Err(TrailMcpArgumentError::new(match path {
            Some(path) => format!("Unknown argument: {path}.{key}."),
            None => format!("Unknown argument: {key}."),
        })),
    }
}
