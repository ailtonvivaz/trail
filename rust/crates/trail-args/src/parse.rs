//! Walks the command tree over a split command line, each command consuming what it declares.

use std::collections::HashMap;

use crate::command::Command;
use crate::error::{Failure, ParseError};
use crate::spec::{Arg, ArgKind, Name, Parsing};
use crate::split::{Element, Index, Split};

#[derive(Clone, Debug, Default)]
struct Parsed {
    values: Vec<String>,
    flag: bool,
}

/// The values a command's arguments received.
#[derive(Debug)]
pub struct Matches<'a> {
    args: &'a [Arg],
    parsed: HashMap<&'static str, Parsed>,
    /// What the command above this one received.
    parent: Option<Box<Matches<'a>>>,
}

impl Matches<'_> {
    pub(crate) fn parent(&self) -> Option<&Self> {
        self.parent.as_deref()
    }

    pub(crate) fn last(&self, key: &str) -> Option<&str> {
        match self.parsed.get(key).and_then(|p| p.values.last()) {
            Some(value) => Some(value),
            None => self.default_of(key),
        }
    }

    pub(crate) fn all(&self, key: &str) -> Vec<&str> {
        match self.parsed.get(key) {
            Some(parsed) if !parsed.values.is_empty() => parsed.values.iter().map(String::as_str).collect(),
            _ => self.default_of(key).into_iter().collect(),
        }
    }

    fn default_of(&self, key: &str) -> Option<&str> {
        self.args.iter().find(|a| a.key == key).and_then(|a| a.default.as_deref())
    }

    pub(crate) fn flag(&self, key: &str) -> bool {
        match self.parsed.get(key) {
            Some(parsed) => parsed.flag,
            // Only an inversion can default to true.
            None => self.args.iter().any(|a| {
                a.key == key
                    && a.switch == Some(true)
                    && a.default.as_deref() == a.names.first().map(Name::synopsis).as_deref()
            }),
        }
    }

    pub(crate) fn is_required(&self, key: &str) -> bool {
        self.args.iter().any(|a| a.key == key && a.required)
    }

    /// `None` when neither side of the flag was given.
    pub(crate) fn given_flag(&self, key: &str) -> Option<bool> {
        self.parsed.get(key).map(|p| p.flag)
    }

    pub(crate) fn missing(&self, key: &str) -> Failure {
        Failure::Missing { key: key.to_owned() }
    }

    pub(crate) fn invalid_value(&self, key: &str, value: &str) -> Failure {
        Failure::InvalidValue { key: key.to_owned(), name: None, value: value.to_owned() }
    }

    fn set_flag(&mut self, arg: &Arg) {
        self.parsed.entry(arg.key).or_default().flag = arg.switch.unwrap_or(true);
    }

    /// Records one value, refusing it here so that errors follow the order of the command line.
    fn push(&mut self, arg: &Arg, name: Option<&Name>, value: String) -> Result<(), ParseError> {
        if !(arg.accepts)(&value) {
            return Err(ParseError::Decoding(Failure::InvalidValue {
                key: arg.key.to_owned(),
                name: name.cloned(),
                value,
            }));
        }
        self.parsed.entry(arg.key).or_default().values.push(value);
        Ok(())
    }
}

/// Reads one command's arguments from the line without consuming it: returns the values and the
/// positions they used.
fn lenient<'a>(args: &'a [Arg], split: &Split) -> Result<(Matches<'a>, Vec<Index>, Split), ParseError> {
    let find = |name: &Name| args.iter().find(|a| a.names.contains(name));
    let mut input = split.clone();
    let mut matches = Matches { args, parsed: HashMap::new(), parent: None };
    let mut used: Vec<Index> = Vec::new();

    while let Some((origin, element)) = input.pop_front() {
        let Element::Option { name, value: attached } = element else { continue };
        let Some(arg) = find(&name) else { continue };
        let mut consumed = Vec::new();
        match arg.kind {
            ArgKind::Flag => {
                if let Some(value) = attached {
                    return Err(ParseError::UnexpectedValue(name, value));
                }
                matches.set_flag(arg);
                consumed.push(origin);
            }
            ArgKind::Option | ArgKind::Positional => {
                let missing = |input: &Split| {
                    if origin.sub.is_some() {
                        let typed = &input.original[origin.input];
                        let composite = match typed.strip_prefix("--") {
                            Some(long) => Name::Long(long.to_owned()),
                            None => Name::LongSingleDash(typed.trim_start_matches('-').to_owned()),
                        };
                        ParseError::MissingValueOrUnknownComposite { short: name.clone(), composite }
                    } else {
                        ParseError::MissingValue(name.clone())
                    }
                };
                let joined = if arg.joined_short { input.joined_value(origin) } else { None };
                if arg.parsing == Parsing::UpToNextOption {
                    let mut found = false;
                    if let Some(value) = attached {
                        matches.push(arg, Some(&name), value)?;
                        consumed.push(origin);
                        found = true;
                    } else if let Some((at, value)) = joined {
                        matches.push(arg, Some(&name), value)?;
                        consumed.extend([origin, at]);
                        input.remove(at);
                        found = true;
                    }
                    consumed.push(origin);
                    input.remove(origin);
                    if matches!(input.elements.first(), Some((_, Element::Value(_)))) {
                        while let Some((at, value)) = input.pop_front_value() {
                            matches.push(arg, Some(&name), value)?;
                            consumed.extend([origin, at]);
                        }
                    } else if !found {
                        return Err(missing(&input));
                    }
                } else if let Some(value) = attached {
                    matches.push(arg, Some(&name), value)?;
                    consumed.push(origin);
                } else if let Some((at, value)) = joined {
                    matches.push(arg, Some(&name), value)?;
                    consumed.extend([origin, at]);
                } else {
                    let next = match arg.parsing {
                        Parsing::Unconditional => input.pop_any_after(origin),
                        _ => input.pop_value_after(origin),
                    };
                    let Some((at, value)) = next else { return Err(missing(&input)) };
                    matches.push(arg, Some(&name), value)?;
                    consumed.extend([origin, at]);
                }
            }
        }
        for index in &consumed {
            input.remove(*index);
        }
        used.extend(consumed);
    }

    let mut unused = split.clone();
    for index in &used {
        unused.remove(*index);
    }
    let captured = positionals(args, &unused, &mut matches, &mut used)?;
    Ok((matches, used, captured))
}

/// Deals the leftover values to the positional arguments in order. Returns what an
/// all-unrecognized argument captured, options included.
fn positionals(
    args: &[Arg],
    unused: &Split,
    matches: &mut Matches<'_>,
    used: &mut Vec<Index>,
) -> Result<Split, ParseError> {
    let mut captured = Split { elements: Vec::new(), original: Vec::new() };
    let mut stack = unused.elements.iter().filter(|(i, _)| i.sub.is_none());
    'arguments: for arg in args {
        if arg.kind != ArgKind::Positional || arg.parsing == Parsing::AllUnrecognized {
            continue;
        }
        loop {
            let Some((index, _)) = stack.find(|(_, e)| matches!(e, Element::Value(_))) else {
                break 'arguments;
            };
            matches.push(arg, None, unused.original[index.input].clone())?;
            used.push(*index);
            if !arg.repeating {
                break;
            }
        }
    }
    let catch_all = args.iter().find(|a| a.kind == ArgKind::Positional && a.parsing == Parsing::AllUnrecognized);
    if let Some(arg) = catch_all {
        for (index, element) in stack {
            captured.elements.push((*index, element.clone()));
            matches.push(arg, None, unused.original[index.input].clone())?;
            used.push(*index);
        }
    }
    Ok(captured)
}

/// What the line asked for.
pub(crate) enum Request<'a, T> {
    Run(T),
    Help { stack: Vec<&'a Command<T>>, hidden: bool },
    Version(String),
    DumpHelp(Vec<&'a Command<T>>),
}

pub(crate) struct Refusal<'a, T> {
    pub stack: Vec<&'a Command<T>>,
    pub error: ParseError,
}

enum Stop<'a, T> {
    Request(Request<'a, T>),
    Error(ParseError),
}

impl<T> From<ParseError> for Stop<'_, T> {
    fn from(error: ParseError) -> Self {
        Stop::Error(error)
    }
}

/// `--help`, `--help-hidden`, `--experimental-dump-help` and `--version` win over other errors.
fn built_ins<'a, T>(stack: &[&'a Command<T>], split: &Split, requires_solo: bool) -> Result<(), Stop<'a, T>> {
    if requires_solo {
        let Some((first, _)) = split.elements.first() else { return Ok(()) };
        if split.elements.iter().any(|(i, _)| i.input != first.input) {
            return Ok(());
        }
    }
    let help = |hidden| Stop::Request(Request::Help { stack: stack.to_vec(), hidden });
    if split.contains_name(&Name::Long("help".to_owned())) || split.contains_name(&Name::Short('h')) {
        return Err(help(false));
    }
    if split.contains_name(&Name::Long("help-hidden".to_owned())) {
        return Err(help(true));
    }
    if split.contains_name(&Name::Long("experimental-dump-help".to_owned())) {
        return Err(Stop::Request(Request::DumpHelp(stack.to_vec())));
    }
    let version = stack.iter().rev().find(|c| !c.version.is_empty());
    match version {
        Some(command) if split.contains_name(&Name::Long("version".to_owned())) => {
            Err(Stop::Request(Request::Version(command.version.clone())))
        }
        _ => Ok(()),
    }
}

fn descend<'a, T>(stack: &mut Vec<&'a Command<T>>, split: &mut Split) -> Result<Option<T>, Stop<'a, T>> {
    let mut parent = None;
    loop {
        let node: &'a Command<T> = stack[stack.len() - 1];
        let (mut matches, used, captured) = lenient(&node.args, split)?;
        matches.parent = parent.take();
        if !captured.elements.is_empty() {
            built_ins(stack, &captured, false)?;
        }
        let built = match node.build {
            Some(build) => match build(&matches) {
                Ok(value) => Some(value),
                Err(failure) => {
                    built_ins(stack, split, false)?;
                    return Err(ParseError::Decoding(failure).into());
                }
            },
            None => None,
        };
        for index in used {
            split.remove(index);
        }

        let next = match split.elements.first() {
            Some((index, Element::Value(_))) => node.child(&split.original[index.input]),
            _ => None,
        };
        if let Some(next) = next {
            let at = split.elements[0].0;
            split.remove(at);
            stack.push(next);
            parent = Some(Box::new(matches));
            continue;
        }
        built_ins(stack, split, true)?;
        if let Some(default) = node.default_subcommand {
            stack.push(node.child(default).ok_or(ParseError::InvalidState)?);
            parent = Some(Box::new(matches));
            continue;
        }
        return Ok(built);
    }
}

/// `help [<subcommand> …]`: the help of the deepest command the names reach.
fn help_command<'a, T>(root: &'a Command<T>, arguments: &[String]) -> Request<'a, T> {
    let mut stack = vec![root];
    for name in arguments.iter().filter(|a| !a.starts_with('-')) {
        match stack[stack.len() - 1].child(name) {
            Some(next) => stack.push(next),
            None => break,
        }
    }
    Request::Help { stack, hidden: false }
}

pub(crate) fn parse<'a, T>(root: &'a Command<T>, arguments: &[String]) -> Result<Request<'a, T>, Refusal<'a, T>> {
    let mut stack = vec![root];
    let mut split = Split::new(arguments)
        .map_err(|invalid| Refusal { stack: vec![root], error: ParseError::InvalidOption(invalid.0) })?;

    // `help` is a command of the root that no definition lists.
    if root.child("help").is_none()
        && let Some((index, Element::Value(value))) = split.elements.first()
        && value == "help"
    {
        return Ok(help_command(root, &arguments[index.input + 1..]));
    }

    let outcome = descend(&mut stack, &mut split).and_then(|built| {
        built_ins(&stack, &split, false)?;
        if split.has_leftovers() {
            let unknown = split.elements.iter().find_map(|(_, e)| match e {
                Element::Option { name, .. } => Some(name.clone()),
                _ => None,
            });
            return Err(match unknown {
                Some(name) => ParseError::UnknownOption(name),
                None => ParseError::UnexpectedValues(split.extra_values()),
            }
            .into());
        }
        Ok(built)
    });
    match outcome {
        Ok(Some(value)) => Ok(Request::Run(value)),
        Ok(None) => Ok(Request::Help { stack, hidden: false }),
        Err(Stop::Request(request)) => Ok(request),
        Err(Stop::Error(error)) => Err(Refusal { stack, error }),
    }
}
