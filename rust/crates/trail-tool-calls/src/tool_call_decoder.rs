//! Reads `{"fill": {"query": "@e3", "text": "Ada"}}`: one tool key with the arguments of that MCP
//! tool, plus the optional step keys `title` and `timeout`. Every check that does not need the device
//! happens here, so a bad step refuses the whole plan before anything runs.

use std::collections::{BTreeMap, BTreeSet};

use crate::step_reader::StepReader;
use crate::tool_spec::ToolSpec;
use crate::{ToolCall, ToolCallError, ToolCallObject, ToolCallStep, ToolCallValue, ToolCallVariables};

pub struct ToolCallDecoder;

enum StepSource {
    Batch,
    Scenario,
}

impl ToolCallDecoder {
    /// The keys a step may carry beside its tool.
    pub const STEP_KEYS: [&'static str; 2] = ["timeout", "title"];

    /// The arguments a batch lets `${NAME}` fill: text typed into the app and the query that finds a
    /// field. In a URL or launch arguments the value could leave the device.
    pub const BATCH_VARIABLE_ARGUMENTS: [&'static str; 2] = ["query", "text"];

    /// Arguments a single call takes that a plan sets once: refused in a step with a pointer.
    const SURFACE_KEYS: [&'static str; 3] = ["actionId", "deviceId", "format"];

    /// The tools a plan can call, in the catalog's order.
    pub fn tool_names() -> impl Iterator<Item = &'static str> {
        ToolSpec::ALL.iter().map(|spec| spec.name)
    }

    /// The argument keys `tool` takes; `None` for a tool a plan cannot call.
    pub fn argument_keys(tool: &str) -> Option<BTreeSet<&'static str>> {
        ToolSpec::named(tool).map(ToolSpec::keys)
    }

    /// Decodes one step. `values` are the `${NAME}` values; a name without one is refused, and so is
    /// a name in an argument outside `variable_arguments` when it is set.
    pub fn decode(
        step: &ToolCallObject,
        index: usize,
        values: &BTreeMap<String, String>,
        variable_arguments: Option<&[&str]>,
    ) -> Result<ToolCallStep, ToolCallError> {
        Self::decode_step(step, index, values, variable_arguments, StepSource::Batch)
    }

    pub fn decode_scenario(
        step: &ToolCallObject,
        index: usize,
        values: &BTreeMap<String, String>,
    ) -> Result<ToolCallStep, ToolCallError> {
        Self::decode_step(step, index, values, None, StepSource::Scenario)
    }

    fn decode_step(
        step: &ToolCallObject,
        index: usize,
        values: &BTreeMap<String, String>,
        variable_arguments: Option<&[&str]>,
        source: StepSource,
    ) -> Result<ToolCallStep, ToolCallError> {
        let refusal = |tool: Option<&str>, field: Option<&str>, message: String| ToolCallError {
            step: index,
            tool: tool.map(str::to_owned),
            field: field.map(str::to_owned),
            message,
        };
        if step.contains_key("id") {
            let message = "A step has no id: name the element inside query and the step with title.";
            return Err(refusal(None, Some("id"), message.to_owned()));
        }
        let tools: Vec<&str> = step.keys().map(String::as_str).filter(|key| !Self::STEP_KEYS.contains(key)).collect();
        let name = match tools[..] {
            [name] => name,
            [] => {
                return Err(refusal(None, None, "A step needs one tool key, like {\"tap\": {...}}.".to_owned()));
            }
            _ => {
                return Err(refusal(None, None, format!("A step has one tool key; found {}.", tools.join(", "))));
            }
        };
        let Some(spec) = ToolSpec::named(name) else {
            let tools: Vec<_> = Self::tool_names().collect();
            let message = format!("{name} cannot run in a batch. Tools: {}.", tools.join(", "));
            return Err(refusal(Some(name), None, message));
        };
        let mut reader = StepReader::new(index, name, values);
        let title = reader.text(step.get("title"), "title")?;
        let maximum = match source {
            StepSource::Batch => 60_000,
            StepSource::Scenario => trail_api::SCENARIO_STEP_TIMEOUT_MAX_MS,
        };
        reader.step_timeout =
            step.get("timeout").map(|value| reader.duration(value, "timeout", maximum)).transpose()?;
        let empty = ToolCallObject::new();
        let arguments = match &step[name] {
            ToolCallValue::Null => &empty,
            ToolCallValue::Object(object) => object,
            other => {
                return Err(
                    reader.error(None, format!("The arguments of {name} are an object; found {}.", other.type_name()))
                );
            }
        };
        let keys = spec.keys();
        if let Some(unknown) = arguments.keys().find(|key| !keys.contains(key.as_str())) {
            let hint = if Self::SURFACE_KEYS.contains(&unknown.as_str()) {
                "The batch sets it once for every step.".to_owned()
            } else {
                format!("{name} takes: {}.", keys.iter().copied().collect::<Vec<_>>().join(", "))
            };
            return Err(reader.error(Some(unknown), format!("Unknown argument {unknown}. {hint}")));
        }
        let summary = spec.summary(arguments);
        if let Some(allowed) = variable_arguments {
            for (key, value) in arguments.iter().filter(|(key, _)| !allowed.contains(&key.as_str())) {
                if let Some(variable) = ToolCallVariables::names_in_value(value).first() {
                    let mut allowed = allowed.to_vec();
                    allowed.sort_unstable();
                    let message = format!("${{{variable}}} goes only in {}, never in {key}.", allowed.join(" or "));
                    return Err(reader.error(Some(key), message));
                }
            }
        }
        let resolved = reader.substitute(arguments)?;
        let call = spec.build(&reader, &resolved)?;
        Ok(ToolCallStep {
            index,
            tool: name.to_owned(),
            title,
            timeout_milliseconds: reader.step_timeout,
            inherits_scenario_timeout: matches!(source, StepSource::Scenario)
                && matches!(&call, ToolCall::Wait(_) | ToolCall::AssertElement(_))
                && reader.step_timeout.is_some()
                && !arguments.contains_key("timeoutMilliseconds"),
            summary,
            call,
            variables: reader.into_used(),
        })
    }
}
