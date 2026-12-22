//! Why a command line was refused, and the words for it.

use crate::spec::{Arg, ArgKind, Name};

/// An error raised while reading parsed values: by the parser or by a command's own checks.
#[derive(Debug, PartialEq)]
pub enum Failure {
    /// A required value is missing.
    Missing { key: String },
    /// A value is not of the argument's type.
    InvalidValue { key: String, name: Option<Name>, value: String },
    /// A command's check: reported with the usage line, exit code 64.
    Validation(String),
    /// Any other failure of a check: reported on its own, exit code 1.
    Other(String),
}

/// A command's check, as `validate =` reports it.
#[derive(Debug, PartialEq, Eq)]
pub struct ValidationError(pub String);

impl ValidationError {
    pub fn new(message: impl Into<String>) -> Self {
        ValidationError(message.into())
    }
}

impl From<ValidationError> for Failure {
    fn from(error: ValidationError) -> Self {
        Failure::Validation(error.0)
    }
}

#[derive(Debug, PartialEq)]
pub(crate) enum ParseError {
    UnknownOption(Name),
    MissingValue(Name),
    MissingValueOrUnknownComposite { short: Name, composite: Name },
    UnexpectedValue(Name, String),
    UnexpectedValues(Vec<String>),
    InvalidOption(String),
    InvalidState,
    UnsupportedShell(Option<String>),
    Decoding(Failure),
}

/// The message and the `Help:` line of a refusal.
pub(crate) fn describe(error: &ParseError, args: &[Arg]) -> (String, String) {
    let visible: Vec<&Arg> = args.iter().filter(|a| a.visible).collect();
    let by_name = |name: &Name| visible.iter().copied().find(|a| a.names.contains(name));
    let by_key = |key: &str| visible.iter().copied().find(|a| a.key == key);
    match error {
        ParseError::UnknownOption(name) => (unknown_option(name, &visible), String::new()),
        ParseError::MissingValue(name) => {
            let help = by_name(name)
                .map(|a| format!("{} <{}>  {}", name.synopsis(), a.value_name, a.help))
                .unwrap_or_default();
            (missing_value(name, by_name(name)), help)
        }
        ParseError::MissingValueOrUnknownComposite { short, composite } => {
            let message = format!(
                "{}\n   or: {} in '{}'",
                unknown_option(composite, &visible),
                missing_value(short, by_name(short)),
                composite.synopsis()
            );
            (message, String::new())
        }
        ParseError::UnexpectedValue(name, value) => (
            format!(
                "The option '{}' does not take any value, but '{value}' was specified.",
                name.synopsis()
            ),
            String::new(),
        ),
        ParseError::UnexpectedValues(values) => match values.as_slice() {
            [] => (String::new(), String::new()),
            [one] => (format!("Unexpected argument '{one}'"), String::new()),
            many => (
                format!("{} unexpected arguments: '{}'", many.len(), many.join("', '")),
                String::new(),
            ),
        },
        ParseError::InvalidOption(option) => (format!("Invalid option: {option}"), String::new()),
        ParseError::InvalidState => (
            "Internal error. Invalid state while parsing command-line arguments.".to_owned(),
            String::new(),
        ),
        ParseError::UnsupportedShell(shell) => {
            let first = match shell {
                Some(shell) => format!("Can't generate completion scripts for '{shell}'."),
                None => "Can't autodetect a supported shell.".to_owned(),
            };
            let message = format!(
                "{first}\nPlease use --generate-completion-script=<shell> with one of:\n    zsh bash fish"
            );
            (message, String::new())
        }
        ParseError::Decoding(Failure::Missing { key }) => {
            let possibilities: Vec<String> = visible
                .iter()
                .filter(|a| a.key == key)
                .map(|a| a.required_synopsis())
                .collect();
            let message = match possibilities.as_slice() {
                [] => format!(
                    "No value set for non-argument var {key}. Replace with a static variable, or let constant."
                ),
                [one] => format!("Missing expected argument '{one}'"),
                many => format!("Missing one of: '{}'", many.join("', '")),
            };
            let help = by_key(key)
                .filter(|a| !a.help.is_empty())
                .map(|a| match a.names.first() {
                    Some(name) => format!("{} <{}>  {}", name.synopsis(), a.value_name, a.help),
                    None => format!("<{}>  {}", a.value_name, a.help),
                })
                .unwrap_or_default();
            (message, help)
        }
        ParseError::Decoding(Failure::InvalidValue { key, name, value }) => {
            let argument = by_key(key);
            let subject = match (name, argument) {
                (Some(name), Some(a)) => format!("{} <{}>", name.synopsis(), a.value_name),
                (None, Some(a)) => format!("<{}>", a.value_name),
                (Some(name), None) => name.synopsis(),
                (None, None) => String::new(),
            };
            let list = argument.map(value_list).unwrap_or_default();
            let message = if subject.is_empty() {
                format!("The value '{value}' is invalid.{list}")
            } else {
                format!("The value '{value}' is invalid for '{subject}'{list}")
            };
            let help = argument
                .map(|a| match (name, a.kind) {
                    (Some(name), ArgKind::Option) => {
                        format!("{} <{}>  {}", name.synopsis(), a.value_name, a.help)
                    }
                    _ => format!("<{}>  {}", a.value_name, a.help),
                })
                .unwrap_or_default();
            (message, help)
        }
        ParseError::Decoding(Failure::Validation(message) | Failure::Other(message)) => {
            (message.clone(), String::new())
        }
    }
}

fn value_list(argument: &Arg) -> String {
    let values = argument.values;
    if values.is_empty() {
        return String::new();
    }
    if values.len() < 6 {
        let quoted: Vec<String> = values.iter().map(|v| format!("'{v}'")).collect();
        let list = match quoted.as_slice() {
            [rest @ .., last] if rest.len() >= 2 => format!("{} or {last}", rest.join(", ")),
            all => all.join(" and "),
        };
        format!(". Please provide one of {list}.")
    } else {
        let list: Vec<String> = values.iter().map(|v| format!("  - {v}")).collect();
        format!(". Please provide one of the following:\n{}", list.join("\n"))
    }
}

fn missing_value(name: &Name, argument: Option<&Arg>) -> String {
    match argument {
        Some(a) => format!("Missing value for '{} <{}>'", name.synopsis(), a.value_name),
        None => format!("Missing value for '{}'", name.synopsis()),
    }
}

fn unknown_option(name: &Name, args: &[&Arg]) -> String {
    let typed = name.synopsis();
    if matches!(name, Name::Short(_)) {
        return format!("Unknown option '{typed}'");
    }
    let suggestion = args
        .iter()
        .flat_map(|a| a.names.iter())
        .filter(|n| !matches!(n, Name::Short(_)))
        .map(|n| (edit_distance(&n.synopsis(), &typed), n))
        .filter(|(distance, _)| *distance < 4)
        .min_by_key(|(distance, _)| *distance);
    match suggestion {
        Some((_, found)) => {
            format!("Unknown option '{typed}'. Did you mean '{}'?", found.synopsis())
        }
        None => format!("Unknown option '{typed}'"),
    }
}

fn edit_distance(source: &str, target: &str) -> usize {
    let target: Vec<char> = target.chars().collect();
    let mut row: Vec<usize> = (0..=target.len()).collect();
    for (i, s) in source.chars().enumerate() {
        let mut diagonal = row[0];
        row[0] = i + 1;
        for (j, t) in target.iter().enumerate() {
            let above = row[j + 1];
            row[j + 1] =
                if s == *t { diagonal } else { 1 + diagonal.min(above).min(row[j]) };
            diagonal = above;
        }
    }
    row[target.len()]
}
