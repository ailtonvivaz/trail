//! The whole command tree, as the parser sees it.

use trail_cli::{Command, TrailCommand};

fn unwired(command: &Command, path: &str, found: &mut Vec<String>) {
    let path = format!("{path} {}", command.name);
    if command.subcommands.is_empty() && command.build.is_none() {
        found.push(path.clone());
    }
    if let Some(default) = command.default_subcommand
        && !command.subcommands.iter().any(|child| child.name == default)
    {
        found.push(format!("{path} (default {default})"));
    }
    for child in &command.subcommands {
        unwired(child, &path, found);
    }
}

#[test]
fn every_command_without_subcommands_runs_something() {
    let mut found = Vec::new();
    unwired(&TrailCommand::command(), "", &mut found);
    assert_eq!(found, Vec::<String>::new());
}
