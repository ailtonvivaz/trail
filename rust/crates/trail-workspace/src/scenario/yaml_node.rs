//! The YAML text as a tree of nodes that keep where they start.

use std::collections::HashMap;
use std::rc::Rc;

use yaml_rust2::parser::{Event, Parser, Tag};
use yaml_rust2::scanner::{Marker, ScanError, TScalarStyle};

use super::{ScenarioDiagnostic, ScenarioDiagnosticCode, ScenarioSourcePosition};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ScalarStyle {
    Plain,
    SingleQuoted,
    DoubleQuoted,
    /// Literal or folded block text.
    Block,
    /// Left to the emitter: plain when the text allows it.
    Any,
}

#[derive(Debug, Clone)]
pub(crate) struct Scalar {
    pub value: String,
    pub style: ScalarStyle,
    /// The tag written in the file (`!!str`).
    pub tag: Option<String>,
}

impl Scalar {
    /// The type a YAML reader gives the value: two keys that differ only here are different keys
    /// to the composer.
    fn resolved_tag(&self) -> &str {
        if let Some(tag) = &self.tag {
            return tag;
        }
        if self.style != ScalarStyle::Plain {
            return "tag:yaml.org,2002:str";
        }
        let lowered = self.value.to_ascii_lowercase();
        match lowered.as_str() {
            "" | "~" | "null" => "tag:yaml.org,2002:null",
            "true" | "false" | "yes" | "no" | "on" | "off" => "tag:yaml.org,2002:bool",
            _ if self.value.parse::<i64>().is_ok() => "tag:yaml.org,2002:int",
            _ if self.value.parse::<f64>().is_ok() => "tag:yaml.org,2002:float",
            _ => "tag:yaml.org,2002:str",
        }
    }
}

#[derive(Debug, Clone)]
pub(crate) enum NodeKind {
    Scalar(Scalar),
    Mapping { pairs: Vec<(Rc<Node>, Rc<Node>)>, flow: bool },
    Sequence { items: Vec<Rc<Node>>, flow: bool },
    Alias,
}

#[derive(Debug, Clone)]
pub(crate) struct Node {
    pub mark: Option<ScenarioSourcePosition>,
    pub kind: NodeKind,
}

impl Node {
    pub(crate) fn scalar(&self) -> Option<&Scalar> {
        match &self.kind {
            NodeKind::Scalar(scalar) => Some(scalar),
            _ => None,
        }
    }

    pub(crate) fn text(&self) -> Option<&str> {
        self.scalar().map(|scalar| scalar.value.as_str())
    }

    pub(crate) fn mapping(&self) -> Option<&[(Rc<Node>, Rc<Node>)]> {
        match &self.kind {
            NodeKind::Mapping { pairs, .. } => Some(pairs),
            _ => None,
        }
    }

    pub(crate) fn sequence(&self) -> Option<&[Rc<Node>]> {
        match &self.kind {
            NodeKind::Sequence { items, .. } => Some(items),
            _ => None,
        }
    }

    /// The value of the first key written `key`.
    pub(crate) fn get(&self, key: &str) -> Option<&Rc<Node>> {
        self.mapping()?.iter().find(|(name, _)| name.text() == Some(key)).map(|(_, value)| value)
    }
}

fn position(mark: Marker) -> ScenarioSourcePosition {
    ScenarioSourcePosition::new(mark.line(), mark.col() + 1)
}

fn syntax(mark: ScenarioSourcePosition, problem: &str) -> ScenarioDiagnostic {
    ScenarioDiagnostic::new(mark, "", ScenarioDiagnosticCode::Syntax, format!("Invalid YAML: {problem}."))
}

struct Composer<'a> {
    parser: Parser<std::str::Chars<'a>>,
    lines: Vec<Vec<char>>,
}

impl Composer<'_> {
    fn next(&mut self) -> Result<(Event, Marker), ScenarioDiagnostic> {
        self.parser.next_token().map_err(|error: ScanError| syntax(position(*error.marker()), error.info()))
    }

    /// Whether the collection starting at `mark` is written in flow style.
    fn is_flow(&self, mark: Marker, open: char) -> bool {
        let line = mark.line().checked_sub(1).and_then(|line| self.lines.get(line));
        line.and_then(|line| line.get(mark.col())) == Some(&open)
    }

    fn node(&mut self, event: Event, mark: Marker) -> Result<Rc<Node>, ScenarioDiagnostic> {
        let mut start = position(mark);
        let kind = match event {
            Event::Scalar(value, style, _, tag) => NodeKind::Scalar(Scalar {
                value,
                style: match style {
                    TScalarStyle::Plain => ScalarStyle::Plain,
                    TScalarStyle::SingleQuoted => ScalarStyle::SingleQuoted,
                    TScalarStyle::DoubleQuoted => ScalarStyle::DoubleQuoted,
                    TScalarStyle::Literal | TScalarStyle::Folded => ScalarStyle::Block,
                },
                tag: tag.map(|Tag { handle, suffix }| format!("{handle}{suffix}")),
            }),
            Event::SequenceStart(..) => {
                let flow = self.is_flow(mark, '[');
                let mut items = Vec::new();
                loop {
                    let (event, mark) = self.next()?;
                    if event == Event::SequenceEnd {
                        break;
                    }
                    items.push(self.node(event, mark)?);
                }
                NodeKind::Sequence { items, flow }
            }
            Event::MappingStart(..) => {
                let flow = self.is_flow(mark, '{');
                let mut pairs = Vec::new();
                loop {
                    let (event, mark) = self.next()?;
                    if event == Event::MappingEnd {
                        break;
                    }
                    let key = self.node(event, mark)?;
                    let (event, mark) = self.next()?;
                    pairs.push((key, self.node(event, mark)?));
                }
                refuse_duplicates(&pairs)?;
                // A block mapping starts at its first key; the parser marks the `:` after it.
                if let Some(first) = pairs.first().and_then(|(key, _)| key.mark).filter(|_| !flow) {
                    start = first;
                }
                NodeKind::Mapping { pairs, flow }
            }
            Event::Alias(_) => NodeKind::Alias,
            _ => return Err(syntax(start, "unexpected end of the document")),
        };
        Ok(Rc::new(Node { mark: Some(start), kind }))
    }
}

/// Two keys that are one to a YAML reader (same text, same type) refuse the file.
fn refuse_duplicates(pairs: &[(Rc<Node>, Rc<Node>)]) -> Result<(), ScenarioDiagnostic> {
    let mut seen: HashMap<(&str, &str), &Node> = HashMap::new();
    for (key, _) in pairs {
        let Some(scalar) = key.scalar() else { continue };
        if let Some(first) = seen.insert((scalar.value.as_str(), scalar.resolved_tag()), key) {
            return Err(ScenarioDiagnostic::new(
                first.mark.unwrap_or(ScenarioSourcePosition::new(1, 1)),
                "",
                ScenarioDiagnosticCode::DuplicateKey,
                format!("Duplicated key \"{}\".", scalar.value),
            ));
        }
    }
    Ok(())
}

/// The single document of `source`; `None` when the text holds none.
pub(crate) fn compose(source: &str) -> Result<Option<Rc<Node>>, ScenarioDiagnostic> {
    let mut composer = Composer {
        parser: Parser::new_from_str(source),
        lines: source.split('\n').map(|line| line.chars().collect()).collect(),
    };
    let mut document = None;
    loop {
        let (event, mark) = composer.next()?;
        match event {
            Event::StreamEnd => return Ok(document),
            Event::StreamStart | Event::DocumentEnd | Event::Nothing => {}
            Event::DocumentStart if document.is_some() => {
                return Err(syntax(position(mark), "expected a single document in the stream"));
            }
            Event::DocumentStart => {}
            event => document = Some(composer.node(event, mark)?),
        }
    }
}
