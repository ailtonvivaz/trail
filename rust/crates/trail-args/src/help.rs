//! Help and usage text.

use crate::command::Command;
use crate::spec::{Arg, ArgKind, Name};

const LABEL_INDENT: usize = 2;
const LABEL_COLUMN: usize = 26;

/// Breaks text at spaces so no line passes `columns`, keeping its own line breaks and indenting
/// every non-empty line.
pub(crate) fn wrap(text: &str, columns: usize, indent: usize) -> String {
    let Some(width) = columns.checked_sub(indent).filter(|w| *w > 0) else {
        return String::new();
    };
    let chars: Vec<char> = text.chars().collect();
    let piece = |from: usize, to: usize| chars[from..to].iter().collect::<String>();
    let mut lines: Vec<String> = Vec::new();
    let mut at = 0;
    loop {
        let end = (at + width).min(chars.len());
        let chunk = &chars[at..end];
        if let Some(found) = chunk.iter().rposition(|c| *c == '\n') {
            let line_break = at + found;
            lines.extend(piece(at, line_break).split('\n').map(str::to_owned));
            at = line_break + 1;
        } else if end == chars.len() {
            lines.push(piece(at, end));
            break;
        } else if let Some(found) = chunk.iter().rposition(|c| *c == ' ') {
            lines.push(piece(at, at + found));
            at += found + 1;
        } else if let Some(found) = chars[at..].iter().position(|c| *c == ' ') {
            lines.push(piece(at, at + found));
            at += found + 1;
        } else {
            lines.push(piece(at, chars.len()));
            break;
        }
    }
    let pad = " ".repeat(indent);
    lines
        .into_iter()
        .map(|line| if line.is_empty() { line } else { format!("{pad}{line}") })
        .collect::<Vec<_>>()
        .join("\n")
}

fn builtin_flag(names: Vec<Name>, help: &'static str) -> Arg {
    let mut arg = Arg::flag().help(help);
    arg.value_name = arg_value_name(&names);
    arg.names = names;
    arg.optional = true;
    arg
}

fn arg_value_name(names: &[Name]) -> String {
    names.iter().find(|n| !matches!(n, Name::Short(_))).map(Name::value).unwrap_or_default()
}

/// The last command's arguments followed by `--version` (when a command of the path has one)
/// and `--help`.
pub(crate) fn listed_arguments<T>(stack: &[&Command<T>]) -> Vec<Arg> {
    let mut args = stack.last().map(|c| c.args.clone()).unwrap_or_default();
    if stack.iter().any(|c| !c.version.is_empty()) {
        args.push(builtin_flag(vec![Name::Long("version".into())], "Show the version."));
    }
    args.push(builtin_flag(
        vec![Name::Short('h'), Name::Long("help".into())],
        "Show help information.",
    ));
    args
}

pub(crate) fn tool_name<T>(stack: &[&Command<T>]) -> String {
    stack.iter().map(|c| c.name).collect::<Vec<_>>().join(" ")
}

fn usage_line<T>(stack: &[&Command<T>], hidden: bool) -> String {
    let Some(command) = stack.last() else { return String::new() };
    let tool = tool_name(stack);
    let all: Vec<&Arg> = command.args.iter().filter(|a| a.visible || hidden).collect();
    let joined = |args: &[&Arg]| args.iter().map(|a| a.synopsis()).collect::<Vec<_>>().join(" ");
    let mut usage = match all.len() {
        0 => tool,
        1..=12 => format!("{tool} {}", joined(&all)),
        _ => {
            let required: Vec<&Arg> = all
                .iter()
                .copied()
                .filter(|a| a.kind == ArgKind::Positional || !a.optional)
                .collect();
            if !required.is_empty() && required.len() <= 12 {
                format!("{tool} [<options>] {}", joined(&required))
            } else {
                format!("{tool} <options>")
            }
        }
    };
    if !command.subcommands.is_empty() {
        if !usage.ends_with(' ') {
            usage.push(' ');
        }
        usage.push_str("<subcommand>");
    }
    usage
}

fn hanging(text: &str) -> String {
    match text.split_once('\n') {
        Some((first, rest)) => {
            let rest: Vec<String> = rest
                .split('\n')
                .map(|l| if l.is_empty() { l.to_owned() } else { format!("       {l}") })
                .collect();
            format!("{first}\n{}", rest.join("\n"))
        }
        None => text.to_owned(),
    }
}

/// `Usage: …` and where to read more, as a refusal ends.
pub(crate) fn usage_message<T>(stack: &[&Command<T>]) -> String {
    let usage = usage_line(stack, false);
    let mut message = format!("Usage: {}", hanging(&usage));
    message.push_str(&format!("\n  See '{} --help' for more information.", tool_name(stack)));
    message
}

struct Entry {
    label: String,
    text: String,
}

fn section(title: &str, entries: &[Entry], columns: usize) -> Option<String> {
    if entries.is_empty() {
        return None;
    }
    let mut out = format!("{}:\n", title.to_uppercase());
    for entry in entries {
        let label = format!("{}{}", " ".repeat(LABEL_INDENT), entry.label);
        let width = label.chars().count();
        out.push_str(&label);
        if !entry.text.is_empty() {
            let wrapped = wrap(&entry.text, columns, LABEL_COLUMN);
            if width < LABEL_COLUMN {
                out.extend(wrapped.chars().skip(width));
            } else {
                out.push('\n');
                out.push_str(&wrapped);
            }
        }
        out.push('\n');
    }
    Some(out)
}

/// Positional arguments, the titled option groups and the untitled options.
type Listing = (Vec<Entry>, Vec<(&'static str, Vec<Entry>)>, Vec<Entry>);

fn entries(args: &[Arg]) -> Listing {
    let mut positionals = Vec::new();
    let mut titled: Vec<(&'static str, Vec<Entry>)> = Vec::new();
    let mut options = Vec::new();
    let mut index = 0;
    while index < args.len() {
        let arg = &args[index];
        let default = arg.default.as_deref().unwrap_or("");
        let values: Vec<&str> = arg.values.iter().copied().filter(|v| !v.is_empty()).collect();
        let notes = match (values.is_empty(), default.is_empty()) {
            (true, true) => String::new(),
            (false, true) => format!("(values: {})", values.join(", ")),
            (true, false) => format!("(default: {default})"),
            (false, false) => {
                format!("(values: {}; default: {default})", values.join(", "))
            }
        };
        // The two sides of an inversion share one line.
        let mut end = index + 1;
        if arg.composite {
            while end < args.len() && args[end].key == arg.key {
                end += 1;
            }
        }
        let label = args[index..end].iter().map(Arg::help_label).collect::<Vec<_>>().join("/");
        let text = [arg.help, notes.as_str()]
            .iter()
            .filter(|s| !s.is_empty())
            .copied()
            .collect::<Vec<_>>()
            .join(" ");
        let entry = Entry { label, text };
        if !arg.section.is_empty() {
            match titled.iter_mut().find(|(title, _)| *title == arg.section) {
                Some((_, list)) => list.push(entry),
                None => titled.push((arg.section, vec![entry])),
            }
        } else if arg.kind == ArgKind::Positional {
            positionals.push(entry);
        } else {
            options.push(entry);
        }
        index = end;
    }
    (positionals, titled, options)
}

/// The full help of the last command of a path.
pub(crate) fn render<T>(stack: &[&Command<T>], columns: usize, hidden: bool) -> String {
    let Some(command) = stack.last() else { return String::new() };
    let args: Vec<Arg> =
        listed_arguments(stack).into_iter().filter(|a| a.visible || hidden).collect();
    let (positionals, titled, options) = entries(&args);

    let subcommands: Vec<Entry> = command
        .subcommands
        .iter()
        .filter(|c| c.visible)
        .map(|c| {
            let mut label = c.name.to_owned();
            if command.default_subcommand == Some(c.name) {
                label.push_str(" (default)");
            }
            Entry { label, text: c.about.to_owned() }
        })
        .collect();

    let mut sections: Vec<String> = Vec::new();
    sections.extend(section("Arguments", &positionals, columns));
    for (title, list) in &titled {
        sections.extend(section(title, list, columns));
    }
    sections.extend(section("Options", &options, columns));
    sections.extend(section("Subcommands", &subcommands, columns));

    let mut about = command.about.to_owned();
    if !command.discussion.is_empty() {
        if !about.is_empty() {
            about.push('\n');
        }
        about.push('\n');
        about.push_str(command.discussion);
    }

    let mut out = String::new();
    if !about.is_empty() {
        out.push_str(&wrap(&format!("OVERVIEW: {about}"), columns, 0));
        out.push_str("\n\n");
    }
    out.push_str(&format!("USAGE: {}\n\n", hanging(&usage_line(stack, hidden))));
    out.push_str(&sections.join("\n"));
    if !subcommands.is_empty() {
        let mut names: Vec<&str> = stack.iter().map(|c| c.name).collect();
        names.insert(1, "help");
        out.push_str(&format!("\n  See '{} <subcommand>' for detailed help.", names.join(" ")));
    }
    out
}
