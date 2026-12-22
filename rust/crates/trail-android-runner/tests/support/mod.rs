//! A command runner that answers from a queue and records what it was asked.

#![allow(dead_code)]

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use trail_android::command::{
    AndroidCommand, CommandError, CommandErrorKind, CommandResult, CommandRunner, CommandTermination,
};

pub fn success(stdout: &str) -> CommandResult {
    CommandResult {
        termination: CommandTermination::Exited(0),
        standard_output: stdout.to_owned(),
        standard_error: String::new(),
    }
}

pub fn failure(stderr: &str) -> CommandResult {
    CommandResult {
        termination: CommandTermination::Exited(1),
        standard_output: String::new(),
        standard_error: stderr.to_owned(),
    }
}

#[derive(Default)]
struct State {
    queue: VecDeque<Result<CommandResult, CommandErrorKind>>,
    commands: Vec<AndroidCommand>,
    /// `am get-current-user` asks, answered apart and kept out of `commands` and the queue.
    user_queries: Vec<Vec<String>>,
    current_user: String,
}

#[derive(Clone, Default)]
pub struct QueueRunner(Arc<Mutex<State>>);

impl QueueRunner {
    pub fn new(results: impl IntoIterator<Item = CommandResult>) -> Self {
        Self::with_user(results, "0\n")
    }

    pub fn with_user(results: impl IntoIterator<Item = CommandResult>, current_user: &str) -> Self {
        let runner = Self::default();
        {
            let mut state = runner.0.lock().unwrap();
            state.queue = results.into_iter().map(Ok).collect();
            state.current_user = current_user.to_owned();
        }
        runner
    }

    pub fn failing(error: CommandErrorKind) -> Self {
        let runner = Self::with_user([], "0\n");
        runner.0.lock().unwrap().queue.push_back(Err(error));
        runner
    }

    pub fn commands(&self) -> Vec<AndroidCommand> {
        self.0.lock().unwrap().commands.clone()
    }

    pub fn user_queries(&self) -> Vec<Vec<String>> {
        self.0.lock().unwrap().user_queries.clone()
    }
}

impl CommandRunner for QueueRunner {
    async fn run(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        let mut state = self.0.lock().unwrap();
        if command.arguments.ends_with(&["am".to_owned(), "get-current-user".to_owned()]) {
            state.user_queries.push(command.arguments.clone());
            return Ok(success(&state.current_user));
        }
        state.commands.push(command.clone());
        match state.queue.pop_front() {
            Some(Ok(result)) => Ok(result),
            Some(Err(kind)) => Err(CommandError::new(kind, &command, Some("sensitive-details".to_owned()))),
            None => Err(CommandError::new(CommandErrorKind::SubprocessFailed, &command, Some("unexpected".to_owned()))),
        }
    }
}
