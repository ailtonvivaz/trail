use std::rc::Rc;

use trail_tool_calls::{ToolCallObject, ToolCallValue};

use super::yaml_emitter::emit;
use super::yaml_node::{Node, NodeKind, Scalar, ScalarStyle};
use super::{Scenario, ScenarioStep, ScenarioVariable};

/// Prints a Scenario in its one canonical YAML form: header in a fixed order, the tool first in
/// each step, arguments as a flow mapping with sorted keys. A recorder or an agent prints through
/// here, so the same Scenario always diffs to nothing, and the text reads back to the same steps.
pub struct ScenarioWriter;

type Pairs = Vec<(Rc<Node>, Rc<Node>)>;

impl ScenarioWriter {
    pub const SCHEMA_COMMENT: &'static str = "# yaml-language-server: $schema=trail-scenario.schema.json\n";

    pub fn yaml(scenario: &Scenario) -> String {
        format!("{}{}", Self::SCHEMA_COMMENT, emit(&document(scenario)))
    }
}

fn document(scenario: &Scenario) -> Rc<Node> {
    let mut pairs: Pairs = vec![(key("name"), text(&scenario.name))];
    if let Some(description) = &scenario.description {
        pairs.push((key("description"), text(description)));
    }
    pairs.push((key("app"), text(&scenario.app)));
    if let Some(platform) = scenario.platform {
        pairs.push((key("platform"), text(platform.as_str())));
    }
    if !scenario.vars.is_empty() {
        let vars = scenario.vars.iter().map(|declared| (key(&declared.name), variable(declared))).collect();
        pairs.push((key("vars"), mapping(vars, false)));
    }
    let steps = scenario.steps.iter().map(step).collect();
    pairs.push((key("steps"), node(NodeKind::Sequence { items: steps, flow: false })));
    mapping(pairs, false)
}

fn variable(variable: &ScenarioVariable) -> Rc<Node> {
    if let Some(value) = variable.default_value.as_ref().filter(|_| !variable.secret) {
        return text(value);
    }
    let mut pairs = Pairs::new();
    if variable.secret {
        pairs.push((key("secret"), plain("true")));
    }
    if let Some(value) = &variable.default_value {
        pairs.push((key("default"), text(value)));
    }
    mapping(pairs, true)
}

fn step(step: &ScenarioStep) -> Rc<Node> {
    // A tool without arguments or modifiers is just its name: `- go_home`.
    let empty = ToolCallValue::Object(ToolCallObject::new());
    if step.call.len() == 1 && step.call.get(&step.tool) == Some(&empty) {
        return plain(&step.tool);
    }
    let mut pairs: Pairs = vec![(key(&step.tool), value(step.call.get(&step.tool).unwrap_or(&empty)))];
    for modifier in ["title", "timeout"] {
        if let Some(written) = step.call.get(modifier) {
            pairs.push((key(modifier), value(written)));
        }
    }
    mapping(pairs, false)
}

fn value(source: &ToolCallValue) -> Rc<Node> {
    match source {
        ToolCallValue::Null => plain("null"),
        ToolCallValue::Bool(flag) => plain(if *flag { "true" } else { "false" }),
        ToolCallValue::Integer(number) => plain(&number.to_string()),
        ToolCallValue::Unsigned(number) => plain(&number.to_string()),
        ToolCallValue::Number(number) => plain(&format!("{number:?}")),
        ToolCallValue::String(string) => text(string),
        ToolCallValue::Array(values) => {
            node(NodeKind::Sequence { items: values.iter().map(value).collect(), flow: true })
        }
        ToolCallValue::Object(object) => {
            mapping(object.iter().map(|(name, item)| (key(name), value(item))).collect(), true)
        }
    }
}

fn node(kind: NodeKind) -> Rc<Node> {
    Rc::new(Node { mark: None, kind })
}

fn mapping(pairs: Pairs, flow: bool) -> Rc<Node> {
    node(NodeKind::Mapping { pairs, flow })
}

fn scalar(value: &str, style: ScalarStyle) -> Rc<Node> {
    node(NodeKind::Scalar(Scalar { value: value.to_owned(), style, tag: None }))
}

fn key(name: &str) -> Rc<Node> {
    scalar(name, ScalarStyle::Plain)
}

fn plain(value: &str) -> Rc<Node> {
    scalar(value, ScalarStyle::Plain)
}

/// Text quoted when a YAML reader could take it for something else (`no`, `1.0`, `null`, ``),
/// so other tools read what the Scenario means; the emitter quotes the rest when it must.
fn text(value: &str) -> Rc<Node> {
    scalar(value, if looks_typed(value) { ScalarStyle::DoubleQuoted } else { ScalarStyle::Any })
}

fn looks_typed(value: &str) -> bool {
    let lowered = value.to_lowercase();
    if ["", "~", "null", "true", "false", "yes", "no", "on", "off", "y", "n"].contains(&lowered.as_str()) {
        return true;
    }
    let unsigned = value.strip_prefix(['-', '+']).unwrap_or(value);
    value.parse::<f64>().is_ok()
        || value.parse::<i64>().is_ok()
        || ["0x", "0o", "."].iter().any(|prefix| unsigned.starts_with(prefix))
}
