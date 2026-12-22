//! The command tree as the script generators read it.

use serde_json::Value;

#[derive(Clone, Copy, PartialEq)]
pub(super) enum Kind {
    Positional,
    Option,
    Flag,
}

pub(super) struct Name {
    pub long: bool,
    pub short: bool,
    pub text: String,
}

impl Name {
    pub fn synopsis(&self) -> String {
        let dashes = if self.long { "--" } else { "-" };
        format!("{dashes}{}", self.text)
    }
}

pub(super) struct Argument {
    pub kind: Kind,
    pub display: bool,
    pub repeating: bool,
    /// Whether its strategy lets it be given again with a single value.
    pub single_value: bool,
    pub names: Vec<Name>,
    pub preferred: Option<Name>,
    pub value_name: String,
    pub list: Vec<String>,
    pub about: String,
}

pub(super) struct Info {
    pub supers: Vec<String>,
    pub name: String,
    pub about: String,
    pub display: bool,
    pub arguments: Vec<Argument>,
    pub subcommands: Vec<Info>,
}

fn text(value: &Value) -> String {
    value.as_str().unwrap_or_default().to_owned()
}

fn items(value: &Value) -> impl Iterator<Item = &Value> {
    value.as_array().into_iter().flatten()
}

fn name(value: &Value) -> Name {
    let kind = value["kind"].as_str().unwrap_or_default();
    Name { long: kind == "long", short: kind == "short", text: text(&value["name"]) }
}

impl Info {
    pub fn new(command: &Value) -> Info {
        Info {
            supers: items(&command["superCommands"]).map(text).collect(),
            name: text(&command["commandName"]),
            about: text(&command["abstract"]),
            display: command["shouldDisplay"].as_bool().unwrap_or(true),
            arguments: items(&command["arguments"])
                .map(|a| Argument {
                    kind: match a["kind"].as_str() {
                        Some("positional") => Kind::Positional,
                        Some("option") => Kind::Option,
                        _ => Kind::Flag,
                    },
                    display: a["shouldDisplay"].as_bool().unwrap_or(true),
                    repeating: a["isRepeating"].as_bool().unwrap_or(false),
                    single_value: matches!(
                        a["parsingStrategy"].as_str(),
                        Some("default" | "unconditional")
                    ),
                    names: items(&a["names"]).map(name).collect(),
                    preferred: a.get("preferredName").map(name),
                    value_name: text(&a["valueName"]),
                    list: items(&a["completionKind"]["list"]["values"]).map(text).collect(),
                    about: text(&a["abstract"]),
                })
                .collect(),
            subcommands: items(&command["subcommands"]).map(Info::new).collect(),
        }
    }

    pub fn context(&self) -> Vec<&str> {
        self.supers.iter().chain([&self.name]).map(String::as_str).collect()
    }

    pub fn function_name(&self) -> String {
        format!("_{}", self.context().join("_"))
    }

    pub fn prefix(&self) -> String {
        format!("__{}", self.supers.first().unwrap_or(&self.name))
    }

    pub fn displayed_subcommands(&self) -> Vec<&Info> {
        self.subcommands.iter().filter(|c| c.display).collect()
    }

    pub fn positionals(&self) -> Vec<&Argument> {
        self.arguments.iter().filter(|a| a.kind == Kind::Positional).collect()
    }
}

/// Ends a `'…'` string, writes a quote and reopens it.
pub(super) fn single_quoted(text: &str) -> String {
    text.replace('\'', "'\\''")
}

pub(super) fn indent(text: &str, by: usize) -> String {
    let pad = " ".repeat(by);
    text.split('\n')
        .map(|l| if l.is_empty() { l.to_owned() } else { format!("{pad}{l}") })
        .collect::<Vec<_>>()
        .join("\n")
}
