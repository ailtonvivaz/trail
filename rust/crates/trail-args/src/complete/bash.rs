//! The bash script. Derived from swift-argument-parser (Apache-2.0).

use super::tool::{Argument, Info, Kind, indent, single_quoted};

pub(super) fn script(root: &Info) -> String {
    let prefix = root.prefix();
    include_str!("script.bash")
        .replace("@NAME@", &root.name)
        .replace("@CURSOR@", &format!("{prefix}_cursor_index_in_current_word"))
        .replace("@OFFER@", &format!("{prefix}_offer_flags_options"))
        .replace("@ADD@", &format!("{prefix}_add_completions"))
        .replace("@CUSTOM@", &format!("{prefix}_custom_complete"))
        .replace("@FUNCTION@", &root.function_name())
        .replace("@FUNCTIONS@", &functions(root))
}

fn words(argument: &Argument) -> Vec<String> {
    if argument.display {
        argument.names.iter().map(|n| n.synopsis()).collect()
    } else {
        Vec::new()
    }
}

fn value_completion(command: &Info, argument: &Argument) -> String {
    if argument.list.is_empty() {
        return String::new();
    }
    let values: Vec<String> = argument.list.iter().map(|v| single_quoted(v)).collect();
    format!("{}_add_completions -W '{}'\n", command.prefix(), values.join("'$'\\n''"))
}

fn functions(command: &Info) -> String {
    let function = command.function_name();
    let subcommands = command.displayed_subcommands();
    let mut result = String::new();
    let mut declare = "";
    if command.supers.is_empty() {
        result.push_str(
            r#"    local state
    state="$(shopt -p;shopt -po)"
    trap "${state//$'\n'/;}" RETURN
    shopt -s extglob
    set +o history +o posix

    local -xr SAP_SHELL=bash
    local -x SAP_SHELL_VERSION
    SAP_SHELL_VERSION="$(IFS='.';printf %s "${BASH_VERSINFO[*]}")"
    local -r SAP_SHELL_VERSION

    local -r cur="${2}"
    local -r prev="${3}"

    local -i positional_number
    local -a unparsed_words=("${COMP_WORDS[@]:1:${COMP_CWORD}}")

"#,
        );
        declare = "local -a ";
    }

    let positionals = command.positionals();
    let group = |kind: Kind, repeating: bool| -> String {
        command
            .arguments
            .iter()
            .filter(|a| a.kind == kind && a.repeating == repeating)
            .flat_map(words)
            .collect::<Vec<_>>()
            .join(" ")
    };
    if command.arguments.iter().any(|a| a.kind != Kind::Positional && !words(a).is_empty()) {
        let count = if positionals.iter().any(|a| a.repeating) {
            "-1".to_owned()
        } else {
            positionals.len().to_string()
        };
        result.push_str(&format!(
            "    {declare}repeating_flags=({})\n    {declare}non_repeating_flags=({})\n    {declare}repeating_options=({})\n    {declare}non_repeating_options=({})\n    {}_offer_flags_options {count}\n",
            group(Kind::Flag, true),
            group(Kind::Flag, false),
            group(Kind::Option, true),
            group(Kind::Option, false),
            command.prefix(),
        ));
    }

    let handlers: Vec<String> = command
        .arguments
        .iter()
        .filter(|a| a.kind == Kind::Option && !words(a).is_empty())
        .map(|a| {
            let cases: Vec<String> =
                words(a).iter().map(|w| format!("'{}'", single_quoted(w))).collect();
            format!(
                "    {})\n{}        return\n        ;;",
                cases.join("|"),
                indent(&value_completion(command, a), 8)
            )
        })
        .collect();
    if !handlers.is_empty() {
        result.push_str(&format!(
            "\n    # Offer option value completions\n    case \"${{prev}}\" in\n{}\n    esac\n",
            handlers.join("\n")
        ));
    }

    let mut cases = String::new();
    for (position, argument) in (1..).zip(&positionals) {
        let completion = value_completion(command, argument);
        if !completion.is_empty() {
            let pattern =
                if argument.repeating { "*".to_owned() } else { position.to_string() };
            cases.push_str(&format!(
                "    {pattern})\n{}        return\n        ;;\n",
                indent(&completion, 8)
            ));
        }
        if argument.repeating {
            break;
        }
    }
    if !cases.is_empty() {
        result.push_str(&format!(
            "\n    # Offer positional completions\n    case \"${{positional_number}}\" in\n{cases}    esac\n"
        ));
    }

    if !subcommands.is_empty() {
        let names: Vec<&str> = subcommands.iter().map(|c| c.name.as_str()).collect();
        let quoted: Vec<String> = names.iter().map(|n| single_quoted(n)).collect();
        result.push_str(&format!(
            r#"
    # Offer subcommand / subcommand argument completions
    local -r subcommand="${{unparsed_words[0]}}"
    unset 'unparsed_words[0]'
    unparsed_words=("${{unparsed_words[@]}}")
    case "${{subcommand}}" in
    {names})
        # Offer subcommand argument completions
        "{function}_${{subcommand}}"
        ;;
    *)
        # Offer subcommand completions
        COMPREPLY+=($(compgen -W '{words}' -- "${{cur}}"))
        ;;
    esac
"#,
            names = names.join("|"),
            words = quoted.join(" "),
        ));
    }

    if result.is_empty() {
        result = "    :\n".to_owned();
    }
    let nested: String = subcommands.iter().map(|c| functions(c)).collect();
    format!("{function}() {{\n{result}}}\n\n{nested}")
}
