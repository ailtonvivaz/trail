//! Reads the arguments of one step, each refusal naming the step, the tool and the argument.

use std::collections::{BTreeMap, BTreeSet};

use serde::de::DeserializeOwned;
use serde_path_to_error::Segment;

use crate::{ToolCallError, ToolCallObject, ToolCallValue, ToolCallVariables};

type Read<T> = Result<T, ToolCallError>;

pub(crate) struct StepReader<'a> {
    step: usize,
    tool: &'a str,
    values: &'a BTreeMap<String, String>,
    used: BTreeSet<String>,
    /// The step's `timeout`: a wait or assertion without its own `timeoutMilliseconds` takes it.
    pub(crate) step_timeout: Option<i64>,
}

impl<'a> StepReader<'a> {
    pub(crate) fn new(step: usize, tool: &'a str, values: &'a BTreeMap<String, String>) -> Self {
        Self { step, tool, values, used: BTreeSet::new(), step_timeout: None }
    }

    /// The names the step used so far.
    pub(crate) fn into_used(self) -> BTreeSet<String> {
        self.used
    }

    pub(crate) fn error(&self, field: Option<&str>, message: impl Into<String>) -> ToolCallError {
        ToolCallError {
            step: self.step,
            tool: Some(self.tool.to_owned()),
            field: field.map(str::to_owned),
            message: message.into(),
        }
    }

    pub(crate) fn substitute(&mut self, arguments: &ToolCallObject) -> Read<ToolCallObject> {
        arguments
            .iter()
            .map(|(key, value)| Ok((key.clone(), value.map_strings(&mut |text| self.resolve(text))?)))
            .collect()
    }

    /// Replaces each `${NAME}` (`NAME` in UPPER_SNAKE_CASE); any other `$` stays as written.
    fn resolve(&mut self, text: &str) -> Read<String> {
        let mut output = String::with_capacity(text.len());
        let mut rest = text;
        while let Some(start) = rest.find("${") {
            output.push_str(&rest[..start]);
            let opened = &rest[start + 2..];
            match opened.split_once('}') {
                Some((name, after)) if ToolCallVariables::is_name(name) => {
                    let Some(value) = self.values.get(name) else {
                        return Err(self.error(None, format!("No value for ${{{name}}}.")));
                    };
                    self.used.insert(name.to_owned());
                    output.push_str(value);
                    rest = after;
                }
                _ => {
                    output.push('$');
                    rest = &rest[start + 1..];
                }
            }
        }
        output.push_str(rest);
        Ok(output)
    }

    pub(crate) fn text(&self, value: Option<&ToolCallValue>, field: &str) -> Read<Option<String>> {
        match value {
            None | Some(ToolCallValue::Null) => Ok(None),
            Some(ToolCallValue::String(text)) if !text.is_empty() => Ok(Some(text.clone())),
            Some(other) => {
                Err(self.error(Some(field), format!("{field} is non-empty text; found {}.", other.type_name())))
            }
        }
    }

    pub(crate) fn bool(&self, value: Option<&ToolCallValue>, field: &str) -> Read<Option<bool>> {
        match value {
            None | Some(ToolCallValue::Null) => Ok(None),
            Some(ToolCallValue::Bool(flag)) => Ok(Some(*flag)),
            Some(other) => {
                Err(self.error(Some(field), format!("{field} is true or false; found {}.", other.type_name())))
            }
        }
    }

    pub(crate) fn integer(&self, value: Option<&ToolCallValue>, field: &str) -> Read<Option<i64>> {
        match value {
            None | Some(ToolCallValue::Null) => Ok(None),
            Some(ToolCallValue::Integer(number)) => Ok(Some(*number)),
            Some(ToolCallValue::Number(number)) if number.fract() == 0.0 && number.abs() < 1e15 => {
                Ok(Some(*number as i64))
            }
            Some(other) => {
                Err(self.error(Some(field), format!("{field} is a whole number; found {}.", other.type_name())))
            }
        }
    }

    /// `500ms`, `5s`, `1.5s` or a number of milliseconds.
    pub(crate) fn duration(&self, value: &ToolCallValue, field: &str, maximum: u64) -> Read<i64> {
        let number = |text: &str| text.parse::<f64>().ok();
        let milliseconds = match value {
            ToolCallValue::Integer(number) => Some(*number as f64),
            ToolCallValue::String(text) => match text.strip_suffix("ms").and_then(number) {
                Some(milliseconds) => Some(milliseconds),
                None => text.strip_suffix('s').and_then(number).map(|seconds| seconds * 1_000.0),
            },
            _ => None,
        };
        match milliseconds {
            Some(milliseconds) if (1.0..=maximum as f64).contains(&milliseconds) => Ok(milliseconds.round() as i64),
            _ => Err(self.error(
                Some(field),
                format!("{field} is a duration from 1ms to {}s, like 500ms or 5s.", maximum / 1_000),
            )),
        }
    }

    /// An element query: an object of the query keys, or text (`@e3` names a snapshot's element, any
    /// other text is the element's `value`, like the CLI's argument).
    pub(crate) fn query(&self, value: Option<&ToolCallValue>, field: &str) -> Read<Option<ToolCallValue>> {
        match value {
            None | Some(ToolCallValue::Null) => Ok(None),
            Some(ToolCallValue::String(text)) => {
                if text.is_empty() {
                    return Err(self.error(Some(field), format!("{field} is not empty.")));
                }
                let key = if ToolCallVariables::is_element_reference(text) { "elementId" } else { "value" };
                let query = ToolCallObject::from([(key.to_owned(), ToolCallValue::String(text.clone()))]);
                Ok(Some(ToolCallValue::Object(query)))
            }
            Some(ToolCallValue::Object(object)) => {
                let allowed = ToolCallVariables::QUERY_KEYS;
                if let Some(unknown) = object.keys().find(|key| !allowed.contains(&key.as_str())) {
                    let message = format!("Unknown query key {unknown}. Keys: {}.", allowed.join(", "));
                    return Err(self.error(Some(&format!("{field}.{unknown}")), message));
                }
                if object.is_empty() {
                    return Err(self.error(Some(field), format!("{field} needs at least one key.")));
                }
                Ok(Some(ToolCallValue::Object(object.clone())))
            }
            Some(other) => {
                Err(self.error(Some(field), format!("{field} is text or an object; found {}.", other.type_name())))
            }
        }
    }

    /// Decodes `value` as the wire type the single call would send.
    pub(crate) fn wire<Wire: DeserializeOwned>(&self, value: &ToolCallValue, field: Option<&str>) -> Read<Wire> {
        let value = serde_json::to_value(value)
            .map_err(|_| self.error(field, format!("The arguments do not fit {}.", self.tool)))?;
        serde_path_to_error::deserialize(value).map_err(|error| self.error(field, self.explain(&error)))
    }

    fn explain(&self, error: &serde_path_to_error::Error<serde_json::Error>) -> String {
        let reason = error.inner().to_string();
        let quoted = |prefix: &str| reason.strip_prefix(prefix).and_then(|rest| rest.split('`').next());
        if let Some(missing) = quoted("missing field `") {
            return format!("Missing argument {missing}.");
        }
        let mut path: Vec<String> = error
            .path()
            .iter()
            .filter_map(|segment| match segment {
                Segment::Map { key } => Some(key.clone()),
                Segment::Seq { index } => Some(format!("Index {index}")),
                Segment::Enum { .. } | Segment::Unknown => None,
            })
            .collect();
        // A key nobody knows is a fault of the object that carries it.
        if quoted("unknown field `").is_some_and(|unknown| path.last().is_some_and(|last| last == unknown)) {
            path.pop();
        }
        // A fraction where a whole number goes is not told by its place.
        let fraction = reason.starts_with("invalid type: floating point") && reason.contains(", expected i64");
        if path.is_empty() || fraction {
            return format!("A value is not one {0} accepts: check each argument against the {0} tool.", self.tool);
        }
        format!("Bad value at {}.", path.join("."))
    }
}
