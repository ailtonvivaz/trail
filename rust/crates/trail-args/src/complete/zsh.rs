//! The zsh script. Derived from swift-argument-parser (Apache-2.0).

use super::tool::{Argument, Info, Kind, indent, single_quoted};

pub(super) fn script(root: &Info) -> String {
    let prefix = root.prefix();
    include_str!("script.zsh")
        .replace("@NAME@", &root.name)
        .replace("@COMPLETE@", &format!("{prefix}_complete"))
        .replace("@CUSTOM@", &format!("{prefix}_custom_complete"))
        .replace("@CURSOR@", &format!("{prefix}_cursor_index_in_current_word"))
        .replace("@FUNCTION@", &root.function_name())
        .replace("@FUNCTIONS@", &functions(root))
}

fn option_spec(text: &str) -> String {
    single_quoted(
        &text.replace('\\', "\\\\").replace(':', "\\:").replace('[', "\\[").replace(']', "\\]"),
    )
}

fn variable(argument: &Argument) -> String {
    match &argument.preferred {
        Some(name) => {
            let underscores = if name.long { "___" } else { "__" };
            format!("{underscores}{}", name.text.replace('-', "_"))
        }
        None => format!("_{}", argument.value_name.replace('-', "_")),
    }
}

fn functions(command: &Info) -> String {
    let function = command.function_name();
    let prefix = command.prefix();
    let mut specs: Vec<String> = Vec::new();
    let mut setup = String::new();
    let mut repeating_positional = "";

    for argument in command.arguments.iter().filter(|a| a.display) {
        let repeating_option =
            argument.kind != Kind::Positional && argument.repeating && argument.single_value;
        let star = if repeating_option { "*" } else { "" };
        let about = if argument.about.is_empty() {
            String::new()
        } else {
            format!("[{}]", option_spec(&argument.about))
        };
        let synopses: Vec<String> =
            argument.names.iter().map(|n| option_spec(&n.synopsis())).collect();
        let line = match synopses.as_slice() {
            [] => {
                if !repeating_positional.is_empty() {
                    continue;
                }
                if argument.repeating {
                    repeating_positional = "*";
                }
                repeating_positional.to_owned()
            }
            [one] => format!("{star}{one}{about}"),
            many => {
                let exclusion =
                    if repeating_option { "*".to_owned() } else { format!("({})", many.join(" ")) };
                format!("{exclusion}'{{{}}}'{about}", many.join(","))
            }
        };
        if argument.kind == Kind::Flag {
            specs.push(format!("'{line}'"));
            continue;
        }
        let action = if argument.list.is_empty() {
            String::new()
        } else {
            let name = variable(argument);
            let values: Vec<String> =
                argument.list.iter().map(|v| format!("'{}'", single_quoted(v))).collect();
            setup.push_str(&format!("local -ar {name}=({})\n", values.join(" ")));
            format!("{{{prefix}_complete \"${{{name}[@]}}\"}}")
        };
        specs.push(format!("'{line}:{}:{action}'", option_spec(&argument.value_name)));
    }

    let subcommands = command.displayed_subcommands();
    let mut handler = String::new();
    if !subcommands.is_empty() {
        specs.push("'(-): :->command'".to_owned());
        specs.push("'(-)*:: :->arg'".to_owned());
        let described: Vec<String> = subcommands
            .iter()
            .map(|c| {
                let name = single_quoted(&c.name.replace('\\', "\\\\").replace(':', "\\:"));
                format!("            '{name}:{}'", single_quoted(&c.about))
            })
            .collect();
        let names: Vec<&str> = subcommands.iter().map(|c| c.name.as_str()).collect();
        handler = format!(
            r#"    case "${{state}}" in
    command)
        local -ar subcommands=(
{described}
        )
        _describe -V subcommand subcommands && ret=0
        ;;
    arg)
        case "${{words[1]}}" in
        {names})
            "{function}_${{words[1]}}" && ret=0
            ;;
        esac
        ;;
    esac
"#,
            described = described.join("\n"),
            names = names.join("|"),
        );
    }

    let prologue = if command.supers.is_empty() {
        r#"    emulate -RL zsh -G
    setopt extendedglob nullglob numericglobsort
    unsetopt aliases banghist

    local -xr SAP_SHELL=zsh
    local -x SAP_SHELL_VERSION
    SAP_SHELL_VERSION="$(builtin emulate zsh -c 'printf %s "${ZSH_VERSION}"')"
    local -r SAP_SHELL_VERSION

    local context state state_descr line
    local -A opt_args

    local -r command_name="${words[1]}"
    local -ar command_line=("${words[@]}")
    local -ir current_word_index="$((CURRENT - 1))"

"#
    } else {
        ""
    };
    let nested: String = subcommands.iter().map(|c| functions(c)).collect();
    format!(
        "{function}() {{\n{prologue}    local -i ret=1\n{setup}    local -ar arg_specs=(\n{specs}\n    )\n    _arguments -w -s -S : \"${{arg_specs[@]}}\" && ret=0\n{handler}\n    return \"${{ret}}\"\n}}\n\n{nested}",
        setup = indent(&setup, 4),
        specs = indent(&specs.join("\n"), 8),
    )
}
