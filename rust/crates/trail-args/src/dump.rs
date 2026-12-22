//! The whole tree as JSON (`--experimental-dump-help`).

use serde_json::{Map, Value, json};

use crate::command::Command;
use crate::help::listed_arguments;
use crate::spec::{Arg, ArgKind, Name, Parsing};

fn name(name: &Name) -> Value {
    match name {
        Name::Long(n) => json!({"kind": "long", "name": n}),
        Name::Short(n) => json!({"kind": "short", "name": n.to_string()}),
        Name::LongSingleDash(n) => json!({"kind": "longWithSingleDash", "name": n}),
    }
}

fn put(map: &mut Map<String, Value>, key: &str, text: &str) {
    if !text.is_empty() {
        map.insert(key.into(), text.into());
    }
}

fn argument(arg: &Arg) -> Value {
    let kind = match arg.kind {
        ArgKind::Flag => "flag",
        ArgKind::Option => "option",
        ArgKind::Positional => "positional",
    };
    let parsing = match arg.parsing {
        Parsing::Default => "default",
        Parsing::Unconditional => "unconditional",
        Parsing::UpToNextOption => "upToNextOption",
        Parsing::AllUnrecognized => "allUnrecognized",
    };
    let mut map = Map::new();
    map.insert("kind".into(), kind.into());
    map.insert("shouldDisplay".into(), arg.visible.into());
    put(&mut map, "sectionTitle", arg.section);
    map.insert("isOptional".into(), arg.optional.into());
    map.insert("isRepeating".into(), arg.repeating.into());
    map.insert("parsingStrategy".into(), parsing.into());
    if arg.kind != ArgKind::Positional {
        map.insert("names".into(), arg.names.iter().map(name).collect());
        if let Some(preferred) = arg.preferred_name() {
            map.insert("preferredName".into(), name(preferred));
        }
    }
    put(&mut map, "valueName", &arg.value_name);
    if let Some(default) = &arg.default {
        map.insert("defaultValue".into(), default.as_str().into());
    }
    if !arg.values.is_empty() {
        map.insert("allValues".into(), json!(arg.values));
        map.insert("completionKind".into(), json!({"list": {"values": arg.values}}));
    }
    put(&mut map, "abstract", arg.help);
    Value::Object(map)
}

/// The description of the last command of `stack`, with `args` as its arguments.
fn describe<T>(stack: &[&Command<T>]) -> Map<String, Value> {
    let mut map = Map::new();
    let Some((command, parents)) = stack.split_last() else { return map };
    if !parents.is_empty() {
        map.insert("superCommands".into(), parents.iter().map(|c| Value::from(c.name)).collect());
    }
    map.insert("shouldDisplay".into(), command.visible.into());
    map.insert("commandName".into(), command.name.into());
    put(&mut map, "abstract", command.about);
    put(&mut map, "discussion", command.discussion);
    if let Some(default) = command.default_subcommand {
        map.insert("defaultSubcommand".into(), default.into());
    }
    let subcommands: Vec<Value> = command
        .subcommands
        .iter()
        .map(|child| {
            let mut path = stack.to_vec();
            path.push(child);
            Value::Object(describe(&path))
        })
        .collect();
    if !subcommands.is_empty() {
        map.insert("subcommands".into(), subcommands.into());
    }
    map.insert("arguments".into(), listed_arguments(stack).iter().map(argument).collect());
    map
}

/// The `help` command every root answers to.
fn help_entry<T>(stack: &[&Command<T>]) -> Value {
    let mut subcommands = Arg::argument();
    subcommands.value_name = "subcommands".into();
    subcommands.optional = true;
    subcommands.repeating = true;
    let mut help = Arg::flag().hidden();
    help.names = vec![
        Name::Short('h'),
        Name::Long("help".into()),
        Name::LongSingleDash("help".into()),
    ];
    help.value_name = "help".into();
    help.optional = true;
    let mut arguments = vec![argument(&subcommands), argument(&help)];
    if stack.iter().any(|c| !c.version.is_empty()) {
        // The entry lists what every command lists, without a second help flag.
        arguments.extend(listed_arguments(stack).iter().rev().nth(1).map(argument));
    }
    json!({
        "superCommands": stack.iter().map(|c| c.name).collect::<Vec<_>>(),
        "shouldDisplay": true,
        "commandName": "help",
        "abstract": "Show subcommand help information.",
        "arguments": arguments,
    })
}

pub(crate) fn tool_info<T>(stack: &[&Command<T>]) -> Value {
    let mut command = describe(stack);
    let subcommands = command.entry("subcommands").or_insert_with(|| Value::Array(Vec::new()));
    if let Value::Array(list) = subcommands {
        list.push(help_entry(stack));
    }
    json!({"serializationVersion": 0, "command": command})
}

pub(crate) fn render<T>(stack: &[&Command<T>]) -> String {
    format!("{:#}", tool_info(stack))
}
