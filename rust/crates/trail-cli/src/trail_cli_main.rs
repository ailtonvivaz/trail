//! The `trail` process: what happens around the command the parser picks.

use std::io::Write;
use std::path::PathBuf;

use trail_args::{Context, Exit, parse, validation_exit};
use trail_client::{TimingFormat, TrailClientConfiguration, TrailClientTiming};
use trail_logging::{Area, LogLevel, LogProcess, LogValue, Logger};

use crate::environment::CommandEnvironment;
use crate::invocation::CommandFailure;
use crate::trail_command::TrailCommand;

static LOG: Logger = Logger::new(Area::Cli, "main");

/// Runs one command line and returns the process's exit code.
pub async fn trail_cli_main(environment: &dyn CommandEnvironment, arguments: Vec<String>) -> i32 {
    let (timing, remaining) = timing_arguments(arguments);
    if let Some(format) = timing {
        TrailClientTiming::shared().enable(format);
    }
    TrailClientTiming::shared().mark_main_entered();
    install_logging(&remaining);
    let code = run(environment, &help_topic_arguments(remaining)).await;
    if let Some(report) = TrailClientTiming::shared().rendered_report() {
        write_error(&format!("{report}\n"));
    }
    code
}

async fn run(environment: &dyn CommandEnvironment, arguments: &[String]) -> i32 {
    let root = TrailCommand::command();
    let context = Context::from_environment();
    let invocation = match parse(&root, arguments, &context) {
        Ok(invocation) => invocation,
        Err(exit) => return emit(&exit),
    };
    match invocation.run(environment).await {
        Ok(()) => 0,
        Err(CommandFailure::Exit(code)) => code,
        Err(CommandFailure::Usage(message)) => emit(&validation_exit(&root, &message)),
        Err(CommandFailure::Help) => match parse(&root, &["--help".to_owned()], &context) {
            Ok(_) => 0,
            Err(exit) => emit(&exit),
        },
    }
}

fn emit(exit: &Exit) -> i32 {
    write_output(&exit.stdout);
    write_error(&exit.stderr);
    exit.code
}

fn write_output(text: &str) {
    let mut output = std::io::stdout().lock();
    if let Err(error) = output.write_all(text.as_bytes()).and_then(|()| output.flush()) {
        LOG.debug("Standard output could not be written.", &[("error", LogValue::private(error))]);
    }
}

fn write_error(text: &str) {
    if let Err(error) = std::io::stderr().lock().write_all(text.as_bytes()) {
        LOG.debug("Standard error could not be written.", &[("error", LogValue::private(error))]);
    }
}

/// `--timing` and `--timing=json` work on every command, so they are read before the parser sees
/// the line. Standard output is untouched: the report goes to standard error.
pub(crate) fn timing_arguments(arguments: Vec<String>) -> (Option<TimingFormat>, Vec<String>) {
    let mut timing = None;
    let mut remaining = Vec::new();
    let mut terminated = false;
    for argument in arguments {
        if !terminated && argument == "--timing" {
            timing = Some(TimingFormat::Table);
            continue;
        }
        if !terminated && let Some(format) = argument.strip_prefix("--timing=").and_then(TimingFormat::named) {
            timing = Some(format);
            continue;
        }
        terminated |= argument == "--";
        remaining.push(argument);
    }
    (timing, remaining)
}

/// Before anything can log. `trail mcp` is a server that lives as long as its client, so it keeps
/// a file of its own; every other invocation shares `cli.log`.
fn install_logging(arguments: &[String]) {
    let serves_mcp = arguments.first().is_some_and(|first| first == "mcp")
        && arguments.get(1).is_none_or(|second| second != "catalog");
    // A terminal has no system log in front of it: what matters to the person running the command
    // also goes to standard error.
    trail_logging::install_platform_log(Some(if serves_mcp { LogLevel::Info } else { LogLevel::Warning }));
    let home: PathBuf = trail_host::paths::user_home().unwrap_or_default();
    let configuration = TrailClientConfiguration::development_default(&|name| std::env::var(name).ok(), &home);
    let process = if serves_mcp { LogProcess::Mcp } else { LogProcess::Cli };
    trail_logging::add_log_file(process, &configuration.data_directory, &configuration.logs_directory());
    // The command group, never its arguments: those can be the user's text or paths.
    let command = arguments.iter().find(|argument| !argument.starts_with('-')).map_or("", String::as_str);
    LOG.debug("Command started", &[("command", LogValue::private(command))]);
}

/// `trail help <topic>` reads a Trail skill topic, as the skill tells agents to; every other
/// `trail help` keeps the command help.
pub(crate) fn help_topic_arguments(arguments: Vec<String>) -> Vec<String> {
    match arguments.as_slice() {
        [help, topic] if help == "help" && trail_mcp::skill::topics().contains(topic) => {
            vec!["guide".to_owned(), topic.clone()]
        }
        _ => arguments,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn line(arguments: &[&str]) -> Vec<String> {
        arguments.iter().map(|argument| (*argument).to_owned()).collect()
    }

    #[test]
    fn the_timing_flag_is_taken_off_the_line_wherever_it_sits() {
        assert_eq!(
            timing_arguments(line(&["tap", "--timing", "--at", "0.5,0.5"])),
            (Some(TimingFormat::Table), line(&["tap", "--at", "0.5,0.5"]))
        );
        assert_eq!(
            timing_arguments(line(&["--timing=json", "sessions"])),
            (Some(TimingFormat::Json), line(&["sessions"]))
        );
        assert_eq!(timing_arguments(line(&["devices", "--json"])), (None, line(&["devices", "--json"])));
        assert_eq!(timing_arguments(line(&["--timing=xml", "devices"])), (None, line(&["--timing=xml", "devices"])));
        assert_eq!(timing_arguments(line(&["type", "--", "--timing"])), (None, line(&["type", "--", "--timing"])));
    }

    #[test]
    fn help_with_a_skill_topic_reads_the_guide_and_other_help_stays_the_command_help() {
        for (typed, read) in [
            (vec!["help", "recovery"], vec!["guide", "recovery"]),
            (vec!["help", "devices"], vec!["help", "devices"]),
            (vec!["help", "tap"], vec!["help", "tap"]),
            (vec!["devices"], vec!["devices"]),
        ] {
            assert_eq!(help_topic_arguments(line(&typed)), line(&read), "{typed:?}");
        }
    }
}
