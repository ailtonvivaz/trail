//! Where the `${NAME}` values of a batch come from, the same for the CLI and the MCP server: values
//! the caller passed (`--env`, `--env-file`) first, then `TRAIL_VAR_NAME` in the environment. No other
//! environment variable is read, so a batch can never name a token the user keeps for something else.

use std::collections::BTreeMap;

use serde_json::Value;

use crate::{TrailClientError, TrailClientErrorCode, TrailClientResult};

/// One step of a batch: the tool name as key, its arguments as value.
pub type TrailActionBatchStep = BTreeMap<String, Value>;

pub struct TrailActionBatchVariables;

impl TrailActionBatchVariables {
    pub const ENVIRONMENT_PREFIX: &'static str = "TRAIL_VAR_";

    /// The arguments a `${NAME}` may fill: text typed into the app and the query that finds a field.
    /// Anywhere else (a URL, launch arguments) the value could leave the device, so it is refused.
    pub const ARGUMENTS_TAKING_VARIABLES: [&'static str; 2] = ["query", "text"];

    /// The values of every name the steps use. A name with no value, or one outside `text` and
    /// `query`, refuses the batch before it runs.
    pub fn resolve(
        steps: &[TrailActionBatchStep],
        explicit: &BTreeMap<String, String>,
        environment: &dyn Fn(&str) -> Option<String>,
    ) -> TrailClientResult<BTreeMap<String, String>> {
        require_variables_in_text_and_query(steps)?;
        let mut values = BTreeMap::new();
        let mut missing: Vec<String> = Vec::new();
        for name in Self::names(steps) {
            let value = explicit
                .get(&name)
                .cloned()
                .or_else(|| environment(&format!("{}{name}", Self::ENVIRONMENT_PREFIX)));
            match value {
                Some(value) => {
                    values.insert(name, value);
                }
                None if !missing.contains(&name) => missing.push(name),
                None => {}
            }
        }
        if missing.is_empty() {
            return Ok(values);
        }
        let used: Vec<String> = missing.iter().map(|name| format!("${{{name}}}")).collect();
        let wanted: Vec<String> =
            missing.iter().map(|name| format!("{}{name}", Self::ENVIRONMENT_PREFIX)).collect();
        let mut error = TrailClientError::new(
            TrailClientErrorCode::InvalidArgument,
            format!("No value for {}. Set {} in the environment.", used.join(", "), wanted.join(", ")),
        );
        for name in missing {
            error = error.detail("variable", name);
        }
        Err(error)
    }

    /// The `${NAME}` names the steps use, in order, once each.
    pub fn names(steps: &[TrailActionBatchStep]) -> Vec<String> {
        let mut names = Vec::new();
        for step in steps {
            for value in step.values() {
                visit(value, &mut names);
            }
        }
        names
    }
}

fn visit(value: &Value, names: &mut Vec<String>) {
    match value {
        Value::String(text) => {
            for name in names_in(text) {
                if !names.contains(&name) {
                    names.push(name);
                }
            }
        }
        Value::Array(items) => items.iter().for_each(|item| visit(item, names)),
        Value::Object(object) => {
            let mut keys: Vec<&String> = object.keys().collect();
            keys.sort();
            keys.into_iter().for_each(|key| visit(&object[key], names));
        }
        _ => {}
    }
}

/// The names a text uses, in order.
fn names_in(text: &str) -> Vec<String> {
    let mut names = Vec::new();
    let mut rest = text;
    while let Some(start) = rest.find("${") {
        rest = &rest[start + 2..];
        let Some(close) = rest.find('}') else { break };
        let name = &rest[..close];
        if is_name(name) {
            names.push(name.to_owned());
        }
        rest = &rest[close + 1..];
    }
    names
}

/// `UPPER_SNAKE_CASE`, starting with a letter.
fn is_name(name: &str) -> bool {
    name.starts_with(|first: char| first.is_ascii_uppercase())
        && name.chars().all(|c| c.is_ascii_uppercase() || c.is_ascii_digit() || c == '_')
}

fn require_variables_in_text_and_query(steps: &[TrailActionBatchStep]) -> TrailClientResult<()> {
    let invalid = |message: String| TrailClientError::new(TrailClientErrorCode::InvalidArgument, message);
    // A page opened by URL could be anyone's: a value typed into it would leave the device.
    if !TrailActionBatchVariables::names(steps).is_empty()
        && let Some(index) = steps.iter().position(|step| step.contains_key("open_url"))
    {
        return Err(invalid(format!(
            "Step {} (open_url): a batch that opens a URL cannot use ${{NAME}}; open it in its own call first.",
            index + 1
        ))
        .detail("step", (index + 1).to_string())
        .detail("tool", "open_url"));
    }
    for (offset, step) in steps.iter().enumerate() {
        for (tool, arguments) in step {
            let Value::Object(arguments) = arguments else { continue };
            for (key, value) in arguments {
                if TrailActionBatchVariables::ARGUMENTS_TAKING_VARIABLES.contains(&key.as_str()) {
                    continue;
                }
                let mut names = Vec::new();
                visit(value, &mut names);
                if let Some(name) = names.first() {
                    return Err(invalid(format!(
                        "Step {} ({tool}): ${{{name}}} goes only in text or query, never in {key}.",
                        offset + 1
                    ))
                    .detail("step", (offset + 1).to_string())
                    .detail("field", key.clone()));
                }
            }
        }
    }
    Ok(())
}
