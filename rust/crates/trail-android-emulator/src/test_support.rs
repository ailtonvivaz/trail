//! Fakes the tests of this crate share.

use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use trail_android::command::{AndroidCommand, CommandError, CommandResult, CommandRunner, CommandTermination};

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// adb in front of a booted guest with no Runner process: `dumpsys display` reports one portrait
/// panel, the boot is complete, `pidof` finds nothing and every other command succeeds silently.
#[derive(Default)]
pub(crate) struct LockedADBExecutor {
    commands: Mutex<Vec<AndroidCommand>>,
}

impl LockedADBExecutor {
    pub(crate) fn commands(&self) -> Vec<AndroidCommand> {
        locked(&self.commands).clone()
    }

    pub(crate) fn count(&self, containing: &str) -> usize {
        locked(&self.commands)
            .iter()
            .filter(|command| command.arguments.iter().any(|argument| argument == containing))
            .count()
    }
}

impl CommandRunner for LockedADBExecutor {
    async fn run(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        let arguments = command.arguments.clone();
        locked(&self.commands).push(command);
        let has = |argument: &str| arguments.iter().any(|candidate| candidate == argument);
        let output = if has("dumpsys") && has("display") {
            "  mOverrideDisplayInfo=DisplayInfo{\"Built-in Screen\", displayId 0\", real 1080 x 2400, rotation 0, density 420 (420.0 x 420.0) dpi}".to_owned()
        } else if has("sys.boot_completed") {
            "1\n".to_owned()
        } else if has("pidof") {
            return Ok(CommandResult {
                termination: CommandTermination::Exited(1),
                standard_output: String::new(),
                standard_error: String::new(),
            });
        } else {
            String::new()
        };
        Ok(CommandResult {
            termination: CommandTermination::Exited(0),
            standard_output: output,
            standard_error: String::new(),
        })
    }
}
