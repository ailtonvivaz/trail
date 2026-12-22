//! The shared command runner as a type of its own.

use std::time::Duration;

use trail_android::command::{AndroidCommand, CommandError, CommandResult, CommandRunner, SharedCommandRunner};

/// `SharedCommandRunner` hides a trait object's lifetime, which the compiler cannot carry through
/// the `Send` check of a spawned teardown; a struct around it has none.
#[derive(Clone)]
pub(crate) struct RunnerHandle(pub(crate) SharedCommandRunner);

impl CommandRunner for RunnerHandle {
    fn run(
        &self,
        command: AndroidCommand,
        timeout: Duration,
    ) -> impl Future<Output = Result<CommandResult, CommandError>> + Send {
        self.0.run_boxed(command, timeout)
    }
}
