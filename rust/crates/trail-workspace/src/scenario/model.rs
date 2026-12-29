use std::collections::{BTreeMap, BTreeSet};
use std::hash::{Hash, Hasher};

use trail_base::DevicePlatform;
use trail_tool_calls::{
    ToolCallDecoder, ToolCallError, ToolCallObject, ToolCallStep, ToolCallValue, ToolCallVariables,
};

use super::ScenarioSourcePosition;

/// A Scenario file (`.trail`): a header and a list of steps a person, an agent or a recorder
/// writes, run in order on one device. Each step is a tool call exactly as a batch sends it
/// (`- fill: { query: Email, text: "${EMAIL}" }`), so a Scenario and a batch share one vocabulary
/// and one way to run. YAML is its canonical form; JSON is read the same way.
#[derive(Debug, Clone, PartialEq)]
pub struct Scenario {
    pub name: String,
    pub description: Option<String>,
    /// The application a step acts on when it names none.
    pub app: String,
    /// Absent: portable across platforms.
    pub platform: Option<DevicePlatform>,
    /// Declared variables, in file order.
    pub vars: Vec<ScenarioVariable>,
    pub steps: Vec<ScenarioStep>,
}

impl Scenario {
    pub fn variable(&self, name: &str) -> Option<&ScenarioVariable> {
        self.vars.iter().find(|variable| variable.name == name)
    }

    /// The `${NAME}` placeholders the steps use, sorted.
    pub fn used_variables(&self) -> Vec<String> {
        let names: BTreeSet<&str> =
            self.steps.iter().flat_map(|step| ToolCallVariables::names_in_step(&step.call)).collect();
        names.into_iter().map(str::to_owned).collect()
    }

    /// The applications whose data a step erases (`erase_app`), known before the Run.
    pub fn erases_data_for(&self) -> Vec<String> {
        let applications: BTreeSet<String> = self
            .steps
            .iter()
            .filter(|step| step.tool == "erase_app")
            .map(|step| match step.call.get(&step.tool) {
                Some(ToolCallValue::Object(arguments)) => match arguments.get("applicationId") {
                    Some(ToolCallValue::String(application)) => application.clone(),
                    _ => self.app.clone(),
                },
                _ => self.app.clone(),
            })
            .collect();
        applications.into_iter().collect()
    }

    /// Where a secret variable may not go, as in a batch: outside `text` and `query` its value could
    /// leave the device, and a Scenario that opens a URL could type it into anyone's page. `None`
    /// when the step is fine.
    pub fn secret_misuse(&self, step: &ScenarioStep, index: usize) -> Option<ToolCallError> {
        let secrets: BTreeSet<&str> =
            self.vars.iter().filter(|variable| variable.secret).map(|variable| variable.name.as_str()).collect();
        if secrets.is_empty() {
            return None;
        }
        let Some(ToolCallValue::Object(arguments)) = step.call.get(&step.tool) else { return None };
        let misuse = |key: &str, message: String| ToolCallError {
            step: index,
            tool: Some(step.tool.clone()),
            field: Some(key.to_owned()),
            message,
        };
        for (key, value) in arguments {
            let argument = ToolCallObject::from([(key.clone(), value.clone())]);
            let names = ToolCallVariables::names_in_step(&argument);
            let Some(name) = names.into_iter().filter(|name| secrets.contains(name)).min() else { continue };
            if !ToolCallDecoder::BATCH_VARIABLE_ARGUMENTS.contains(&key.as_str()) {
                let message = format!("The secret ${{{name}}} goes only in text or query, never in {key}.");
                return Some(misuse(key, message));
            }
            if self.steps.iter().any(|step| step.tool == "open_url") {
                return Some(misuse(key, format!("A scenario that opens a URL cannot use the secret ${{{name}}}.")));
            }
        }
        None
    }

    /// Every step decoded with `values` for its `${NAME}` placeholders: the calls the Run makes.
    pub fn decoded_steps(&self, values: &BTreeMap<String, String>) -> Result<Vec<ToolCallStep>, ToolCallError> {
        self.steps
            .iter()
            .enumerate()
            .map(|(index, step)| match self.secret_misuse(step, index) {
                Some(misuse) => Err(misuse),
                None => ToolCallDecoder::decode_scenario(&step.call_with_defaults(&self.app), index, values),
            })
            .collect()
    }
}

/// A variable a Scenario declares: `USER: Ada` (a default) or `PASSWORD: { secret: true }`.
/// Without a default the Run needs a value for it.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ScenarioVariable {
    pub name: String,
    pub default_value: Option<String>,
    /// Masked wherever a Run shows it: run.json, step messages, logs.
    pub secret: bool,
}

impl ScenarioVariable {
    pub fn new(name: impl Into<String>) -> Self {
        Self { name: name.into(), default_value: None, secret: false }
    }
}

/// One step: the tool call as written, with its `title` and `timeout` beside the tool key.
#[derive(Debug, Clone)]
pub struct ScenarioStep {
    /// The tool's name (`fill`).
    pub tool: String,
    pub title: Option<String>,
    /// The step in a few words, `${NAME}` left as written: `fill "Email"`.
    pub summary: String,
    /// Where the step starts in the file. Not part of the step's identity.
    pub position: Option<ScenarioSourcePosition>,
    /// The step object as written: `{"fill": {...}, "title": "..."}`.
    pub call: ToolCallObject,
    /// The step's own lines in the file, from its dash to the next step.
    pub source: String,
}

impl ScenarioStep {
    /// The tools whose `applicationId` defaults to the Scenario's app when the step names none.
    const APPLICATION_SCOPED_TOOLS: [&'static str; 8] = [
        "wait_for_element",
        "wait_for_settled",
        "assert_element",
        "scroll",
        "launch_app",
        "terminate_app",
        "erase_app",
        "send_push",
    ];

    /// What the step passes to its tool and how long it waits, as written (`${NAME}` included).
    pub fn arguments(&self) -> ToolCallObject {
        let mut arguments = match self.call.get(&self.tool) {
            Some(ToolCallValue::Object(object)) => object.clone(),
            _ => ToolCallObject::new(),
        };
        if let Some(timeout) = self.call.get("timeout") {
            arguments.insert("timeout".to_owned(), timeout.clone());
        }
        arguments
    }

    /// The call with the Scenario's app as `applicationId` where the tool takes one and the step
    /// left it out.
    pub fn call_with_defaults(&self, app: &str) -> ToolCallObject {
        let mut call = self.call.clone();
        if !Self::APPLICATION_SCOPED_TOOLS.contains(&self.tool.as_str()) {
            return call;
        }
        let mut arguments = match call.get(&self.tool) {
            Some(ToolCallValue::Object(object)) => object.clone(),
            _ => ToolCallObject::new(),
        };
        if !arguments.contains_key("applicationId") {
            arguments.insert("applicationId".to_owned(), app.into());
            call.insert(self.tool.clone(), ToolCallValue::Object(arguments));
        }
        call
    }
}

impl PartialEq for ScenarioStep {
    fn eq(&self, other: &Self) -> bool {
        self.call == other.call
    }
}

impl Hash for ScenarioStep {
    fn hash<H: Hasher>(&self, state: &mut H) {
        self.tool.hash(state);
    }
}
