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

/// Answers each manifest path with fixed bytes and records what was asked.
pub(crate) struct StaticArtFetcher {
    files: std::collections::HashMap<String, Vec<u8>>,
    requested: Mutex<Vec<String>>,
}

impl StaticArtFetcher {
    pub(crate) fn new(files: std::collections::HashMap<String, Vec<u8>>) -> Self {
        Self { files, requested: Mutex::default() }
    }

    pub(crate) fn requested(&self) -> Vec<String> {
        locked(&self.requested).clone()
    }
}

#[async_trait::async_trait]
impl crate::AndroidDeviceArtFetching for StaticArtFetcher {
    async fn fetch(&self, url: &str) -> Result<Vec<u8>, crate::AndroidDeviceArtError> {
        locked(&self.requested).push(url.to_owned());
        let path = reqwest::Url::parse(url).map(|url| url.path().to_owned()).unwrap_or_default();
        let path = path
            .split("/device-art-resources/")
            .last()
            .and_then(|rest| rest.split_once('/').map(|(_, path)| path.to_owned()).or(Some(rest.to_owned())))
            .unwrap_or_default();
        self.files.get(&path).cloned().ok_or(crate::AndroidDeviceArtError::HttpStatus(404))
    }
}
