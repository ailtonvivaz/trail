//! Shell completion scripts (`--generate-completion-script[=<shell>]`).

use crate::command::Command;
use crate::dump;
use crate::error::{self, ParseError};
use crate::help;
use crate::{Context, EXIT_USAGE, Exit};

mod bash;
mod fish;
mod tool;
mod zsh;

use tool::Info;

const FLAG: &str = "--generate-completion-script";

fn refusal<T>(root: &Command<T>, error: &ParseError) -> Exit {
    let (message, _) = error::describe(error, &[]);
    Exit {
        stdout: String::new(),
        stderr: format!("Error: {message}\n{}\n", help::usage_message(&[root])),
        code: EXIT_USAGE,
    }
}

/// Answers a request for a script, or for a completion from inside one.
pub(crate) fn requested<T>(
    root: &Command<T>,
    arguments: &[String],
    context: &Context,
) -> Option<Exit> {
    // No argument of this tree has a computed completion, so there is never one to answer.
    if arguments.first().is_some_and(|a| a == "---completion") {
        return Some(refusal(root, &ParseError::InvalidState));
    }
    let before_terminator = arguments.iter().take_while(|a| *a != "--").count();
    let (at, argument) = arguments[..before_terminator]
        .iter()
        .enumerate()
        .find(|(_, a)| *a == FLAG || a.starts_with(&format!("{FLAG}=")))?;
    let named = match argument.split_once('=') {
        Some((_, shell)) => Some(shell.to_owned()),
        None => arguments[..before_terminator]
            .get(at + 1)
            .filter(|next| !next.starts_with('-'))
            .cloned(),
    };
    let shell = named.clone().or_else(|| {
        let path = context.shell.as_deref()?;
        path.split('/').rfind(|p| !p.is_empty()).map(str::to_owned)
    });
    let info = || Info::new(&dump::tool_info(&[root])["command"]);
    let script = match shell.as_deref() {
        Some("zsh") => zsh::script(&info()),
        Some("bash") => bash::script(&info()),
        Some("fish") => fish::script(&info()),
        _ => return Some(refusal(root, &ParseError::UnsupportedShell(named))),
    };
    Some(Exit::text(script))
}
