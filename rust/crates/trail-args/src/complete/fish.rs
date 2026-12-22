//! The fish script. Derived from swift-argument-parser (Apache-2.0).

use super::tool::{Argument, Info, Kind, indent};

pub(super) fn script(root: &Info) -> String {
    let prefix = root.prefix();
    let name = |suffix: &str| format!("{prefix}_{suffix}");
    include_str!("script.fish")
        .replace("@NAME@", &root.name)
        .replace("@OFFER_OPTIONS@", &name("should_offer_completions_for_flags_or_options"))
        .replace("@OFFER_POSITIONAL@", &name("should_offer_completions_for_positional"))
        .replace("@PARSE_TOKENS@", &name("parse_tokens"))
        .replace("@TOKENS@", &name("tokens"))
        .replace("@PARSE_SUBCOMMAND@", &name("parse_subcommand"))
        .replace("@DIRECTORIES@", &name("complete_directories"))
        .replace("@CUSTOM@", &name("custom_completion"))
        .replace("@CASES@", &cases(root))
        .replace("@COMPLETIONS@", &completions(root).join("\n"))
}

fn quoted(text: &str) -> String {
    text.replace('\\', "\\\\").replace('\'', "\\'")
}

fn completable(command: &Info) -> impl Iterator<Item = &Argument> {
    command.arguments.iter().filter(|a| a.display && !(a.list.is_empty() && a.names.is_empty()))
}

fn option_spec(argument: &Argument) -> Option<String> {
    let short = argument.names.iter().find(|n| n.short);
    let long = argument.names.iter().find(|n| n.long);
    let spec = match (short, long) {
        (Some(short), Some(long)) => format!("{}/{}", short.text, long.text),
        (Some(name), None) | (None, Some(name)) => name.text.clone(),
        (None, None) => return None,
    };
    Some(match argument.kind {
        Kind::Option => format!("{spec}={}", if argument.repeating { "+" } else { "" }),
        _ => spec,
    })
}

fn cases(command: &Info) -> String {
    let positionals = command.positionals();
    let repeating = if positionals.iter().any(|a| a.repeating) { "-r " } else { "" };
    let specs: Vec<String> =
        completable(command).filter_map(option_spec).map(|s| format!("'{}'", quoted(&s))).collect();
    let subcommands = command.displayed_subcommands();
    let switch = if subcommands.is_empty() {
        String::new()
    } else {
        let nested: Vec<String> = subcommands.iter().map(|c| cases(c)).collect();
        format!("\n    switch $unparsed_tokens[1]\n{}\n    end", nested.join("\n"))
    };
    let text = format!(
        "case '{}'\n    {}_parse_subcommand {repeating}{} {}{switch}",
        command.name,
        command.prefix(),
        positionals.len(),
        specs.join(" "),
    );
    indent(&text, 4)
}

fn segments(argument: &Argument) -> Vec<String> {
    let mut segments = Vec::new();
    if !argument.names.is_empty() {
        for name in &argument.names {
            let option = if name.long {
                "-l"
            } else if name.short {
                "-s"
            } else {
                "-o"
            };
            segments.push(format!("{option} '{}'", quoted(&name.text)));
        }
        if !argument.about.is_empty() {
            segments.push(format!("-d '{}'", quoted(&argument.about)));
        }
    }
    let requires = if argument.kind == Kind::Positional { "" } else { "r" };
    if !argument.list.is_empty() {
        segments.push(format!("-{requires}fka '{}'", argument.list.join(" ")));
    } else if argument.kind != Kind::Flag {
        segments.push(format!("-{requires}fka ''"));
    }
    segments
}

fn completions(command: &Info) -> Vec<String> {
    let initial = command.supers.first().unwrap_or(&command.name);
    let prefix = format!("complete -c '{initial}' -n '");
    let context = command.context().join(" ");
    let mut lines = Vec::new();
    let mut position = 0;
    let mut comparison = "";
    for argument in completable(command) {
        let condition = if argument.kind == Kind::Positional {
            if !comparison.is_empty() {
                continue;
            }
            if argument.repeating {
                comparison = " -ge";
            }
            position += 1;
            format!(
                "{}_should_offer_completions_for_positional \"{context}\" {position}{comparison}",
                command.prefix()
            )
        } else {
            let mut names: Vec<String> = if argument.repeating {
                Vec::new()
            } else {
                argument.names.iter().map(|n| format!(" {}", n.text)).collect()
            };
            names.sort();
            format!(
                "{}_should_offer_completions_for_flags_or_options \"{context}\"{}",
                command.prefix(),
                names.concat()
            )
        };
        lines.push(format!("{prefix}{condition}' {}", segments(argument).join(" ")));
    }
    position += 1;
    let subcommands = command.displayed_subcommands();
    for child in &subcommands {
        lines.push(format!(
            "{prefix}{}_should_offer_completions_for_positional \"{context}\" {position}' -fa '{}' -d '{}'",
            command.prefix(),
            child.name,
            quoted(&child.about)
        ));
    }
    for child in &subcommands {
        lines.extend(completions(child));
    }
    lines
}
