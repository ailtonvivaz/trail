//! A declarative command line parser: a tree of commands, typed values, and the help, usage,
//! errors, exit codes and completion scripts that go with them.

#![forbid(unsafe_code)]

mod command;
mod complete;
mod dump;
mod error;
mod help;
mod parse;
mod spec;
mod split;
mod typed;

pub use command::{Build, Command};
pub use error::{Failure, ValidationError};
pub use parse::Matches;
pub use spec::{Arg, ArgKind, Name, Parsing};
pub use typed::{ArgValue, Arguments, Field};

use error::ParseError;

/// The exit code of a command line that was refused.
pub const EXIT_USAGE: i32 = 64;

/// What the surroundings decide about the output.
#[derive(Clone, Debug, Default)]
pub struct Context {
    /// The width help is wrapped to.
    pub columns: usize,
    /// The user's shell, for a completion script that names none.
    pub shell: Option<String>,
}

impl Context {
    /// `COLUMNS`, else the terminal's width, else 80; the shell from `SHELL`.
    pub fn from_environment() -> Self {
        let columns = std::env::var("COLUMNS")
            .ok()
            .and_then(|v| v.parse().ok())
            .or_else(|| terminal_size::terminal_size().map(|(width, _)| usize::from(width.0)))
            .unwrap_or(80);
        Context { columns, shell: std::env::var("SHELL").ok() }
    }
}

/// Text to print and the code to end with, instead of running a command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Exit {
    pub stdout: String,
    pub stderr: String,
    pub code: i32,
}

impl Exit {
    fn text(text: impl Into<String>) -> Self {
        let mut stdout = text.into();
        stdout.push('\n');
        Exit { stdout, stderr: String::new(), code: 0 }
    }

    fn refusal(stderr: String, code: i32) -> Self {
        Exit { stdout: String::new(), stderr: stderr + "\n", code }
    }
}

/// Parses `arguments` (without the program's name) against the tree under `root`.
pub fn parse<T>(root: &Command<T>, arguments: &[String], context: &Context) -> Result<T, Exit> {
    if let Some(exit) = complete::requested(root, arguments, context) {
        return Err(exit);
    }
    match parse::parse(root, arguments) {
        Ok(parse::Request::Run(value)) => Ok(value),
        Ok(parse::Request::Help { stack, hidden }) => {
            Err(Exit::text(help::render(&stack, context.columns, hidden)))
        }
        Ok(parse::Request::Version(version)) => Err(Exit::text(version)),
        Ok(parse::Request::DumpHelp(stack)) => Err(Exit::text(dump::render(&stack))),
        Err(refusal) => Err(refused(root, &refusal, arguments, context)),
    }
}

/// The refusal of a command that parsed and then found its values unusable.
pub fn validation_exit<T>(root: &Command<T>, message: &str) -> Exit {
    Exit::refusal(format!("Error: {message}\n{}", help::usage_message(&[root])), EXIT_USAGE)
}

fn refused<T>(
    root: &Command<T>,
    refusal: &parse::Refusal<'_, T>,
    arguments: &[String],
    context: &Context,
) -> Exit {
    let args = refusal.stack.last().map(|c| c.args.as_slice()).unwrap_or_default();
    let (message, help) = error::describe(&refusal.error, args);
    let message = if message.is_empty() { message } else { format!("Error: {message}\n") };
    if let ParseError::Decoding(Failure::Other(_)) = refusal.error {
        return Exit::refusal(message.trim_end_matches('\n').to_owned(), 1);
    }
    let help = if help.is_empty() { help } else { format!("Help:  {help}\n") };
    // A refusal of an empty line shows the whole help in place of the usage line.
    let usage = if arguments.is_empty() {
        format!("\n{}", help::render(&[root], context.columns, false))
    } else {
        help::usage_message(&refusal.stack)
    };
    Exit::refusal(format!("{message}{help}{usage}"), EXIT_USAGE)
}
