use std::collections::{BTreeMap, HashSet};
use std::rc::Rc;

use trail_base::DevicePlatform;
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::ApplicationTarget;
use trail_tool_calls::{ToolCallDecoder, ToolCallObject, ToolCallValue, ToolCallVariables};

use super::source_guard::{self, ScenarioLimits};
use super::yaml_emitter::emit;
use super::yaml_node::{Node, NodeKind, ScalarStyle, compose};
use super::{
    Scenario, ScenarioDiagnostic, ScenarioDiagnosticCode as Code, ScenarioDiagnosticLimit,
    ScenarioDiagnosticLimitKind as Kind, ScenarioSourcePosition, ScenarioStep, ScenarioValidationFailure,
    ScenarioVariable,
};

static LOG: Logger = Logger::new(Area::Workspace, "scenario-parser");

/// Reads a Scenario file (YAML, or JSON — the same path) into a `Scenario`.
///
/// Two phases: the text is composed into nodes that keep their `line:column`; the reader walks
/// the nodes, builds the model and reports every problem at the node that has it. A typed decoder
/// would lose the position of semantic errors and would read `yes`/`on` as booleans: here a
/// plain scalar is `true`/`false`, `null`, a number or text.
///
/// Every step is checked by the batch's own decoder (`ToolCallDecoder`), so a file that
/// validates is a list of calls a batch would accept — no second set of rules.
pub struct ScenarioParser;

impl ScenarioParser {
    pub fn parse(source: &str) -> Result<Scenario, ScenarioValidationFailure> {
        // One leading byte order mark is part of the encoding, not of the text; the guard refuses
        // one anywhere else.
        let source = source.strip_prefix('\u{FEFF}').unwrap_or(source);
        if let Some(problem) = source_guard::first_problem(source) {
            return Err(ScenarioValidationFailure::new(vec![problem]));
        }
        let root = match compose(source) {
            Ok(Some(root)) => root,
            Ok(None) => {
                return Err(ScenarioValidationFailure::new(vec![ScenarioDiagnostic::new(
                    ScenarioSourcePosition::new(1, 1),
                    "",
                    Code::MissingKey,
                    "The file is empty.",
                )]));
            }
            Err(diagnostic) => return Err(ScenarioValidationFailure::new(vec![diagnostic])),
        };
        let mut reader = NodeReader::new(source.split('\n').map(str::to_owned).collect());
        reader.check_structure(&root, "");
        match reader.scenario(&root) {
            Some(scenario) if reader.diagnostics.is_empty() => Ok(scenario),
            _ => Err(ScenarioValidationFailure::new(reader.diagnostics)),
        }
    }
}

struct Keyed<'a> {
    key: &'a str,
    key_node: &'a Rc<Node>,
    value: &'a Rc<Node>,
}

const HEADER_KEYS: [&str; 6] = ["name", "description", "app", "platform", "vars", "steps"];
const VARIABLE_KEYS: [&str; 2] = ["default", "secret"];
/// A stand-in for a variable without a default while validating: the decoder needs a value.
const PROBE_VALUE: &str = "x";

fn join(path: &str, key: &str) -> String {
    if path.is_empty() { key.to_owned() } else { format!("{path}.{key}") }
}

fn position(node: &Node) -> ScenarioSourcePosition {
    node.mark.unwrap_or(ScenarioSourcePosition::new(1, 1))
}

fn keyed(pair: &(Rc<Node>, Rc<Node>)) -> Option<Keyed<'_>> {
    let (key_node, value) = pair;
    Some(Keyed { key: key_node.text()?, key_node, value })
}

fn field<'a, 'b>(pairs: &'b [Keyed<'a>], key: &str) -> Option<&'b Keyed<'a>> {
    pairs.iter().find(|pair| pair.key == key)
}

/// The node of `field` (`query.label`) inside the step's arguments.
fn locate<'a>(field: Option<&str>, step: &'a Node, tool: &str) -> Option<&'a Rc<Node>> {
    let field = field?;
    if ToolCallDecoder::STEP_KEYS.contains(&field) {
        return step.get(field);
    }
    field.split('.').try_fold(step.get(tool)?, |current, part| current.get(part))
}

fn known_tools() -> String {
    ToolCallDecoder::tool_names().collect::<Vec<_>>().join(", ")
}

struct NodeReader {
    /// The file's lines, to quote a step as written.
    lines: Vec<String>,
    diagnostics: Vec<ScenarioDiagnostic>,
    declared: Vec<ScenarioVariable>,
    /// Nodes visited by every walk of this reader. A tree that shares nodes (an alias handed back
    /// as the anchored node itself) holds one node many times over and a walk visits each time:
    /// the count, not the size of the text, bounds the work.
    visits: usize,
}

impl NodeReader {
    fn new(lines: Vec<String>) -> Self {
        Self { lines, diagnostics: Vec::new(), declared: Vec::new(), visits: 0 }
    }

    /// Counts one visited node; `false` once the budget is gone, with one diagnostic at the node
    /// that crossed it. Every walk over the tree calls it first and stops on `false`.
    fn visit(&mut self, node: &Node, path: &str) -> bool {
        self.visits += 1;
        if self.visits <= ScenarioLimits::NODE_VISITS {
            return true;
        }
        if self.visits == ScenarioLimits::NODE_VISITS + 1 {
            let message = format!(
                "The file is too large to read: it has more than {} nodes once repeated values are counted.",
                ScenarioLimits::NODE_VISITS
            );
            self.too_large(node, path, Kind::Nodes, ScenarioLimits::NODE_VISITS, message);
        }
        false
    }

    // MARK: Header

    fn scenario(&mut self, root: &Node) -> Option<Scenario> {
        let pairs = self.mapping(root, "", "The scenario")?;
        self.reject_unknown(&pairs, &HEADER_KEYS, "");

        if let Some(vars) = field(&pairs, "vars") {
            self.declared = self.variables(vars.value);
        }
        let name = self.required(field(&pairs, "name"), root, "name").and_then(|node| self.string(node, "name"));
        let description = field(&pairs, "description").and_then(|pair| self.string(pair.value, "description"));
        let app = self.required(field(&pairs, "app"), root, "app").and_then(|node| {
            let identifier = self.string(node, "app")?;
            match ApplicationTarget::identifier(identifier.as_str()) {
                Ok(_) => Some(identifier),
                Err(error) => {
                    self.fail(node, "app", Code::InvalidValue, error.message);
                    None
                }
            }
        });
        let mut platform = None;
        if let Some(pair) = field(&pairs, "platform")
            && let Some(raw) = self.string(pair.value, "platform")
        {
            platform = DevicePlatform::ALL.into_iter().find(|platform| platform.as_str() == raw);
            if platform.is_none() {
                let message = format!("Unknown platform \"{raw}\"; use ios or android.");
                self.fail(pair.value, "platform", Code::InvalidValue, message);
            }
        }

        let mut steps = Vec::new();
        let list = self.required(field(&pairs, "steps"), root, "steps");
        if let Some(list) = list {
            match list.sequence() {
                Some(items) => {
                    if items.is_empty() {
                        self.fail(list, "steps", Code::MissingKey, "A scenario needs at least one step.");
                    }
                    if let Some(over) = items.get(ScenarioLimits::STEPS) {
                        let path = format!("steps[{}]", ScenarioLimits::STEPS);
                        let message = format!("A scenario has at most {} steps.", ScenarioLimits::STEPS);
                        self.too_large(over, &path, Kind::Steps, ScenarioLimits::STEPS, message);
                    }
                    for (index, node) in items.iter().take(ScenarioLimits::STEPS).enumerate() {
                        steps.extend(self.step(node, index, app.as_deref()));
                    }
                }
                None => self.fail(list, "steps", Code::InvalidValue, "`steps` is a list of steps."),
            }
        }
        let scenario = Scenario { name: name?, description, app: app?, platform, vars: self.declared.clone(), steps };
        for (index, step) in scenario.steps.iter().enumerate() {
            let Some(misuse) = scenario.secret_misuse(step, index) else { continue };
            let Some(node) = list.and_then(Node::sequence).and_then(|items| items.get(index)) else { continue };
            let at = locate(misuse.field.as_deref(), node, &step.tool).unwrap_or(node);
            self.fail(at, &format!("steps[{index}].{}", step.tool), Code::InvalidValue, misuse.message);
        }
        Some(scenario)
    }

    /// `NAME: default` or `NAME: { secret: true, default: value }`.
    fn variables(&mut self, node: &Node) -> Vec<ScenarioVariable> {
        let Some(pairs) = self.mapping(node, "vars", "`vars`") else { return Vec::new() };
        let mut variables = Vec::new();
        let mut seen = HashSet::new();
        for pair in &pairs {
            let path = format!("vars.{}", pair.key);
            // A repeated name is reported by `check_structure`; the first declaration stands.
            if !seen.insert(pair.key) {
                continue;
            }
            if seen.len() > ScenarioLimits::VARIABLES {
                let message = format!("A scenario declares at most {} variables.", ScenarioLimits::VARIABLES);
                self.too_large(pair.key_node, "vars", Kind::Variables, ScenarioLimits::VARIABLES, message);
                break;
            }
            if !ToolCallVariables::is_name(pair.key) {
                let message = "A variable name is UPPER_SNAKE_CASE, like EMAIL or API_TOKEN.";
                self.fail(pair.key_node, &path, Code::InvalidValue, message);
                continue;
            }
            let mut variable = ScenarioVariable::new(pair.key);
            if let Some(scalar) = pair.value.scalar() {
                // `NAME:` and `NAME: ~` have no default, like `NAME: {}`; an empty default is `""`.
                let null = scalar.style == ScalarStyle::Plain
                    && ["", "~", "null", "Null", "NULL"].contains(&scalar.value.as_str());
                variable.default_value = (!null).then(|| scalar.value.clone());
            } else if let Some(fields) = self.mapping(pair.value, &path, "A variable") {
                self.reject_unknown(&fields, &VARIABLE_KEYS, &path);
                for entry in &fields {
                    match entry.key {
                        "default" => match entry.value.text() {
                            Some(text) => variable.default_value = Some(text.to_owned()),
                            None => {
                                let path = format!("{path}.default");
                                let message = format!("{path} is text.");
                                self.fail(entry.value, &path, Code::InvalidValue, message);
                            }
                        },
                        "secret" => {
                            variable.secret = self.boolean(entry.value, &format!("{path}.secret")).unwrap_or(false);
                        }
                        _ => {}
                    }
                }
            }
            variables.push(variable);
        }
        variables
    }

    // MARK: Steps

    fn step(&mut self, node: &Node, index: usize, app: Option<&str>) -> Option<ScenarioStep> {
        let path = format!("steps[{index}]");
        // `- go_home`: a tool without arguments, written as its name.
        if let Some(tool) = node.text() {
            if ToolCallDecoder::argument_keys(tool).is_none() {
                let message = format!("Unknown tool {tool}. Tools: {}.", known_tools());
                self.fail(node, &format!("{path}.{tool}"), Code::UnknownTool, message);
                return None;
            }
            let call = ToolCallObject::from([(tool.to_owned(), ToolCallValue::Object(ToolCallObject::new()))]);
            return self.decoded_step(tool, call, node, index, app);
        }
        let pairs = self.mapping(node, &path, "A step")?;
        if let Some(id) = field(&pairs, "id") {
            let message = "A step has no id: name the element inside query and the step with title.";
            self.fail(id.key_node, &format!("{path}.id"), Code::UnknownKey, message);
            return None;
        }
        let tools: Vec<&Keyed<'_>> =
            pairs.iter().filter(|pair| !ToolCallDecoder::STEP_KEYS.contains(&pair.key)).collect();
        let [tool_pair] = tools[..] else {
            match tools.get(1) {
                None => {
                    let message = "A step needs one tool, like `- tap: { query: Save }`.";
                    self.fail(node, &path, Code::MissingTool, message);
                }
                Some(second) => {
                    let found: Vec<&str> = tools.iter().map(|pair| pair.key).collect();
                    let message = format!("A step has one tool; found {}.", found.join(", "));
                    self.fail(second.key_node, &path, Code::MultipleTools, message);
                }
            }
            return None;
        };
        let tool = tool_pair.key;
        let tool_path = format!("{path}.{tool}");
        let Some(keys) = ToolCallDecoder::argument_keys(tool) else {
            let message = format!("Unknown tool {tool}. Tools: {}.", known_tools());
            self.fail(tool_pair.key_node, &tool_path, Code::UnknownTool, message);
            return None;
        };
        let before = self.diagnostics.len();
        if let Some(arguments) = tool_pair.value.mapping() {
            for pair in arguments.iter().filter_map(keyed).filter(|pair| !keys.contains(pair.key)) {
                let accepted: Vec<&str> = keys.iter().copied().collect();
                let message = format!("Unknown argument {}. {tool} takes: {}.", pair.key, accepted.join(", "));
                self.fail(pair.key_node, &format!("{tool_path}.{}", pair.key), Code::UnknownKey, message);
            }
        }
        self.check_variables(node, &path);
        self.check_no_element_references(tool_pair.value, &tool_path);
        if self.diagnostics.len() != before {
            return None;
        }

        let ToolCallValue::Object(mut call) = self.value(node, &path) else { return None };
        // `- go_home:` with nothing after it is the same step as `- go_home`.
        if call.get(tool) == Some(&ToolCallValue::Null) {
            call.insert(tool.to_owned(), ToolCallValue::Object(ToolCallObject::new()));
        }
        self.decoded_step(tool, call, node, index, app)
    }

    /// Checks the step with the batch's decoder and keeps it as written.
    fn decoded_step(
        &mut self,
        tool: &str,
        call: ToolCallObject,
        node: &Node,
        index: usize,
        app: Option<&str>,
    ) -> Option<ScenarioStep> {
        let path = format!("steps[{index}]");
        let mut step = ScenarioStep {
            tool: tool.to_owned(),
            title: None,
            summary: tool.to_owned(),
            position: Some(position(node)),
            call,
            source: String::new(),
        };
        let mut probe = BTreeMap::new();
        for variable in &self.declared {
            let value = variable.default_value.clone().unwrap_or_else(|| PROBE_VALUE.to_owned());
            probe.entry(variable.name.clone()).or_insert(value);
        }
        let call = step.call_with_defaults(app.unwrap_or("com.example.app"));
        match ToolCallDecoder::decode_scenario(&call, index, &probe) {
            Ok(decoded) => {
                step.title = decoded.title;
                step.summary = decoded.summary;
                step.source = self.source(node);
                Some(step)
            }
            Err(error) => {
                let at = locate(error.field.as_deref(), node, tool).map_or(node, AsRef::as_ref);
                let path = match error.field.as_deref() {
                    Some(field) if ToolCallDecoder::STEP_KEYS.contains(&field) => format!("{path}.{field}"),
                    Some(field) => format!("{path}.{tool}.{field}"),
                    None => path,
                };
                self.fail(at, &path, Code::InvalidValue, error.message);
                None
            }
        }
    }

    /// The lines of a step, from its dash to the next line that is not part of it, without the
    /// list's indentation. A step that does not start its own line (JSON, one-line lists) is
    /// written again from its nodes.
    fn source(&self, node: &Node) -> String {
        let start = position(node);
        if let Some(first) = self.lines.get(start.line - 1) {
            let spaces = |line: &str| line.len() - line.trim_start_matches(' ').len();
            let indentation = spaces(first);
            let mut lead = first.chars().take(start.column - 1).skip(indentation);
            if lead.next() == Some('-') && lead.all(|character| character == ' ') {
                let rest = self.lines[start.line..].iter().take_while(|line| {
                    let text = line.trim_start_matches(' ');
                    text.is_empty() || text == "\r" || spaces(line) > indentation
                });
                let mut block: Vec<&String> = std::iter::once(first).chain(rest).collect();
                while block.last().is_some_and(|line| line.chars().all(char::is_whitespace)) {
                    block.pop();
                }
                let dedented: Vec<&str> = block.iter().map(|line| &line[indentation.min(spaces(line))..]).collect();
                return dedented.join("\n");
            }
        }
        let item = Rc::new(node.clone());
        let list = Node { mark: None, kind: NodeKind::Sequence { items: vec![item], flow: false } };
        let written = emit(&list).trim_matches(['\n', '\r']).to_owned();
        if written.is_empty() {
            LOG.debug("Step text not written again", &[("line", LogValue::public(start.line))]);
        }
        written
    }

    /// Every `${NAME}` in the step names a declared variable.
    fn check_variables(&mut self, node: &Node, path: &str) {
        let mut scalars = Vec::new();
        self.scalars(node, path, &mut scalars);
        for scalar in scalars {
            let Some(text) = scalar.text() else { continue };
            for name in ToolCallVariables::names_in_text(text) {
                if !self.declared.iter().any(|variable| variable.name == name) {
                    let message = format!("${{{name}}} is not declared; add it under vars.");
                    self.fail(scalar, path, Code::UndeclaredVariable, message);
                }
            }
        }
    }

    /// `@e3` lives in one agent's screen; a file names elements by label, id or role.
    fn check_no_element_references(&mut self, node: &Node, path: &str) {
        if !self.visit(node, path) {
            return;
        }
        let Some(pairs) = node.mapping() else { return };
        for pair in pairs.iter().filter_map(keyed) {
            let path = format!("{path}.{}", pair.key);
            let reference = pair.value.text().filter(|text| {
                ["query", "within", "elementId"].contains(&pair.key)
                    && (ToolCallVariables::is_element_reference(text) || pair.key == "elementId")
            });
            match reference {
                Some(text) => {
                    let message = format!(
                        "{text} names an element of one screen read; a scenario names it by \
                         accessibilityIdentifier, else by label or role."
                    );
                    self.fail(pair.value, &path, Code::InvalidValue, message);
                }
                None => self.check_no_element_references(pair.value, &path),
            }
        }
    }

    // MARK: Structure

    /// Mappings read by key text, in one pass over the tree: a YAML reader tells `TRUE` from
    /// `"TRUE"` (two tags), the file means one key, so a repeat is refused at the second key. Also
    /// refuses a scalar longer than the limit.
    fn check_structure(&mut self, node: &Node, path: &str) {
        if !self.visit(node, path) {
            return;
        }
        match &node.kind {
            NodeKind::Scalar(scalar) => {
                if scalar.value.len() > ScenarioLimits::SCALAR_BYTES {
                    let message = format!("Text longer than {} bytes.", ScenarioLimits::SCALAR_BYTES);
                    self.too_large(node, path, Kind::Text, ScenarioLimits::SCALAR_BYTES, message);
                }
            }
            NodeKind::Mapping { pairs, .. } => {
                let mut seen = HashSet::new();
                for (key_node, value) in pairs {
                    let Some(key) = key_node.text() else {
                        // Reported where the keys are read; the value is still checked.
                        self.check_structure(value, path);
                        continue;
                    };
                    let at = join(path, key);
                    self.check_structure(key_node, &at);
                    if !seen.insert(key) {
                        let message = format!("Duplicated key \"{key}\".");
                        self.fail(key_node, &at, Code::DuplicateKey, message);
                        continue;
                    }
                    self.check_structure(value, &at);
                }
            }
            NodeKind::Sequence { items, .. } => {
                for (index, item) in items.iter().enumerate() {
                    self.check_structure(item, &format!("{path}[{index}]"));
                }
            }
            NodeKind::Alias => {}
        }
    }

    // MARK: Values

    /// The node as the JSON value a batch would send.
    fn value(&mut self, node: &Node, path: &str) -> ToolCallValue {
        if !self.visit(node, path) {
            return ToolCallValue::Null;
        }
        match &node.kind {
            NodeKind::Scalar(scalar) if scalar.style != ScalarStyle::Plain => scalar.value.as_str().into(),
            NodeKind::Scalar(scalar) => plain_value(&scalar.value),
            NodeKind::Mapping { pairs, .. } => ToolCallValue::Object(
                pairs
                    .iter()
                    .map(|(key, value)| (key.text().unwrap_or_default().to_owned(), self.value(value, path)))
                    .collect(),
            ),
            NodeKind::Sequence { items, .. } => {
                ToolCallValue::Array(items.iter().map(|item| self.value(item, path)).collect())
            }
            NodeKind::Alias => ToolCallValue::Null,
        }
    }

    /// Every scalar value under `node`, keys left out.
    fn scalars<'a>(&mut self, node: &'a Node, path: &str, found: &mut Vec<&'a Node>) {
        if !self.visit(node, path) {
            return;
        }
        match &node.kind {
            NodeKind::Scalar(_) => found.push(node),
            NodeKind::Mapping { pairs, .. } => {
                for (_, value) in pairs {
                    self.scalars(value, path, found);
                }
            }
            NodeKind::Sequence { items, .. } => {
                for item in items {
                    self.scalars(item, path, found);
                }
            }
            NodeKind::Alias => {}
        }
    }

    // MARK: Helpers

    fn fail(&mut self, node: &Node, path: &str, code: Code, message: impl Into<String>) {
        self.diagnostics.push(ScenarioDiagnostic::new(position(node), path, code, message));
    }

    fn too_large(&mut self, node: &Node, path: &str, kind: Kind, maximum: usize, message: String) {
        let limit = ScenarioDiagnosticLimit::new(kind, maximum);
        self.diagnostics.push(ScenarioDiagnostic::too_large(position(node), path, limit, message));
    }

    fn mapping<'a>(&mut self, node: &'a Node, path: &str, what: &str) -> Option<Vec<Keyed<'a>>> {
        let Some(mapping) = node.mapping() else {
            self.fail(node, path, Code::InvalidValue, format!("{what} is a mapping of keys."));
            return None;
        };
        let mut pairs = Vec::new();
        for pair in mapping {
            match keyed(pair) {
                Some(pair) => pairs.push(pair),
                None => self.fail(&pair.0, path, Code::InvalidValue, "A key is plain text."),
            }
        }
        Some(pairs)
    }

    fn reject_unknown(&mut self, pairs: &[Keyed<'_>], allowed: &[&str], path: &str) {
        for pair in pairs.iter().filter(|pair| !allowed.contains(&pair.key)) {
            let message = format!("Unknown key {}. Keys: {}.", pair.key, allowed.join(", "));
            self.fail(pair.key_node, &join(path, pair.key), Code::UnknownKey, message);
        }
    }

    fn required<'a>(&mut self, pair: Option<&Keyed<'a>>, node: &Node, key: &str) -> Option<&'a Node> {
        let Some(pair) = pair else {
            self.fail(node, key, Code::MissingKey, format!("The scenario needs {key}."));
            return None;
        };
        Some(pair.value)
    }

    fn string(&mut self, node: &Node, path: &str) -> Option<String> {
        let text = node.text().filter(|text| !text.is_empty()).map(str::to_owned);
        if text.is_none() {
            self.fail(node, path, Code::InvalidValue, format!("{path} is non-empty text."));
        }
        text
    }

    fn boolean(&mut self, node: &Node, path: &str) -> Option<bool> {
        match node.text() {
            Some("true") => Some(true),
            Some("false") => Some(false),
            _ => {
                self.fail(node, path, Code::InvalidValue, format!("{path} is true or false."));
                None
            }
        }
    }
}

/// `-?[0-9]+(\.[0-9]+)?([eE][-+]?[0-9]+)?`: decimal numbers only, so `0x10`, `1_000` and `.5`
/// stay text.
fn is_decimal(text: &str) -> bool {
    fn digits(text: &str) -> Option<&str> {
        let rest = text.trim_start_matches(|character: char| character.is_ascii_digit());
        (rest.len() < text.len()).then_some(rest)
    }
    let Some(mut rest) = digits(text.strip_prefix('-').unwrap_or(text)) else { return false };
    if let Some(fraction) = rest.strip_prefix('.') {
        let Some(after) = digits(fraction) else { return false };
        rest = after;
    }
    if let Some(exponent) = rest.strip_prefix(['e', 'E']) {
        let Some(after) = digits(exponent.strip_prefix(['-', '+']).unwrap_or(exponent)) else { return false };
        rest = after;
    }
    rest.is_empty()
}

fn plain_value(text: &str) -> ToolCallValue {
    match text {
        "true" => ToolCallValue::Bool(true),
        "false" => ToolCallValue::Bool(false),
        "null" | "~" | "" => ToolCallValue::Null,
        _ if !is_decimal(text) => text.into(),
        _ => {
            if let Ok(integer) = text.parse() {
                return ToolCallValue::Integer(integer);
            }
            if let Ok(unsigned) = text.parse() {
                return ToolCallValue::Unsigned(unsigned);
            }
            match text.parse::<f64>().ok().and_then(serde_json::Number::from_f64) {
                Some(number) => serde_json::Value::Number(number).into(),
                None => text.into(),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn whole_identifiers_above_the_signed_range_round_trip_without_rounding() {
        for text in ["9223372036854775809", "18446744073709551615"] {
            let value = plain_value(text);
            assert_eq!(serde_json::to_string(&value).unwrap(), text);
        }
    }

    fn leaf() -> Rc<Node> {
        let scalar = super::super::yaml_node::Scalar { value: "x".to_owned(), style: ScalarStyle::Any, tag: None };
        Rc::new(Node { mark: None, kind: NodeKind::Scalar(scalar) })
    }

    /// A tree that holds one node many times over: `levels` levels, each a sequence of the level
    /// below twice, so a walk visits 2^levels nodes.
    fn shared_tree(levels: usize) -> Rc<Node> {
        (0..levels).fold(leaf(), |node, _| {
            Rc::new(Node { mark: None, kind: NodeKind::Sequence { items: vec![node.clone(), node], flow: false } })
        })
    }

    /// The same, with mappings: each level is a mapping of two keys that hold the level below.
    fn shared_mappings(levels: usize) -> Rc<Node> {
        (0..levels).fold(leaf(), |node, _| {
            let pairs = vec![(leaf(), node.clone()), (leaf(), node)];
            Rc::new(Node { mark: None, kind: NodeKind::Mapping { pairs, flow: false } })
        })
    }

    #[test]
    fn every_walk_over_the_tree_stops_at_the_node_budget() {
        let root = shared_tree(22);
        let limit = Some(ScenarioDiagnosticLimit::new(Kind::Nodes, ScenarioLimits::NODE_VISITS));
        let only_the_budget = |reader: &NodeReader| {
            let codes: Vec<Code> = reader.diagnostics.iter().map(|diagnostic| diagnostic.code).collect();
            assert_eq!(codes, [Code::TooLarge]);
            assert_eq!(reader.diagnostics[0].limit, limit);
            assert!(reader.diagnostics[0].message.contains(&ScenarioLimits::NODE_VISITS.to_string()));
        };

        let mut structure = NodeReader::new(Vec::new());
        structure.check_structure(&root, "");
        only_the_budget(&structure);

        let mut scalars = NodeReader::new(Vec::new());
        scalars.scalars(&root, "", &mut Vec::new());
        only_the_budget(&scalars);

        let mut values = NodeReader::new(Vec::new());
        values.value(&root, "");
        only_the_budget(&values);

        let mut references = NodeReader::new(Vec::new());
        references.check_no_element_references(&shared_mappings(22), "");
        only_the_budget(&references);
    }

    #[test]
    fn a_tree_within_the_budget_is_walked_in_full() {
        let mut reader = NodeReader::new(Vec::new());
        reader.check_structure(&shared_tree(10), "");
        assert_eq!(reader.diagnostics, []);
    }
}
