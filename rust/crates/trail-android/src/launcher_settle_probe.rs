//! Reads whether a booted Android guest has put its Home (launcher) in front.

use std::path::PathBuf;
use std::time::Duration;

use crate::command::{AndroidCommand, CommandError, CommandResult, CommandRunner, SharedCommandRunner};
use crate::device_user::{AndroidDeviceUser, AndroidDeviceUserResolver};
use crate::shell_command::{AndroidShellCommand, AndroidShellWord};

/// `sys.boot_completed` flips before the launcher is in front: an `app launch` issued in the gap
/// starts the app and the launcher then resumes over it, so every element action answers
/// `application_not_foreground`.
///
/// Two reads, both through the activity and package managers: the Home package
/// (`cmd package resolve-activity` for the HOME category) and the package of the activity resumed
/// now (`dumpsys activity activities`). Settled means they are the same package.
pub struct AndroidLauncherSettleProbe {
    adb_path: PathBuf,
    serial: String,
    runner: SharedCommandRunner,
    command_timeout: Duration,
    user_resolver: AndroidDeviceUserResolver,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum Observation {
    /// The Home package is the one resumed.
    Settled,
    /// Something else is resumed (boot animation tail, setup wizard, a crashed launcher).
    NotSettled { resumed_package: String },
    /// The guest answered in a shape this probe cannot read; the caller does not wait on it.
    Unobservable,
}

impl AndroidLauncherSettleProbe {
    pub fn new(
        adb_path: impl Into<PathBuf>,
        serial: impl Into<String>,
        runner: SharedCommandRunner,
        command_timeout: Duration,
    ) -> Self {
        Self {
            adb_path: adb_path.into(),
            serial: serial.into(),
            runner,
            command_timeout,
            user_resolver: AndroidDeviceUserResolver::new(),
        }
    }

    pub async fn observe(&self) -> Result<Observation, CommandError> {
        let user = self.user_resolver.current(&self.adb_path, &self.serial, &self.runner).await;
        let home = self.run(Self::home_arguments(user)).await?;
        let Some(home_package) = home.termination.succeeded().then(|| home_package(&home.standard_output)).flatten()
        else {
            return Ok(Observation::Unobservable);
        };
        let resumed = self.run(Self::resumed_arguments()).await?;
        let Some(resumed_package) =
            resumed.termination.succeeded().then(|| resumed_package(&resumed.standard_output)).flatten()
        else {
            return Ok(Observation::Unobservable);
        };
        Ok(if resumed_package == home_package {
            Observation::Settled
        } else {
            Observation::NotSettled { resumed_package }
        })
    }

    pub fn home_arguments(user: AndroidDeviceUser) -> Vec<String> {
        let mut words: Vec<AndroidShellWord> = ["cmd", "package", "resolve-activity"].map(Into::into).to_vec();
        words.extend(user.words());
        words.extend(
            ["--brief", "-a", "android.intent.action.MAIN", "-c", "android.intent.category.HOME"]
                .map(AndroidShellWord::from),
        );
        AndroidShellCommand::new(words).adb_arguments()
    }

    pub fn resumed_arguments() -> Vec<String> {
        vec![
            "shell".to_owned(),
            "dumpsys activity activities | grep -E 'topResumedActivity|ResumedActivity'".to_owned(),
        ]
    }

    async fn run(&self, arguments: Vec<String>) -> Result<CommandResult, CommandError> {
        let mut all = vec!["-s".to_owned(), self.serial.clone()];
        all.extend(arguments);
        let mut command = AndroidCommand::new(&self.adb_path, all);
        command.output_limit_bytes = 256 * 1_024;
        self.runner.run(command, self.command_timeout).await
    }
}

fn lines(output: &str) -> impl DoubleEndedIterator<Item = &str> {
    output.split(['\n', '\r']).filter(|line| !line.is_empty())
}

/// `--brief` prints `priority=0 preferredOrder=0 match=...` then `package/.Activity`.
pub fn home_package(output: &str) -> Option<String> {
    lines(output).rev().find_map(|line| package_of_component(line.trim()))
}

/// `topResumedActivity=ActivityRecord{abc u0 pkg/.Activity t12}` (Android 10+) or
/// `mResumedActivity: ActivityRecord{abc u0 pkg/.Activity t12}`; the first one wins.
pub fn resumed_package(output: &str) -> Option<String> {
    lines(output)
        .filter(|line| line.contains("ActivityRecord{"))
        .find_map(|line| line.split_whitespace().find_map(package_of_component))
}

fn package_of_component(token: &str) -> Option<String> {
    let (package, _) = token.split_once('/')?;
    (package.contains('.') && package.chars().all(|c| c.is_alphanumeric() || c == '.' || c == '_'))
        .then(|| package.to_owned())
}

#[cfg(test)]
mod tests {
    use super::{home_package, resumed_package};

    #[test]
    fn reads_the_home_package_from_a_brief_resolve_activity_answer() {
        let output = "priority=0 preferredOrder=0 match=0x108000 specificIndex=-1 isDefault=true\n\
                      com.google.android.apps.nexuslauncher/.NexusLauncherActivity\n";

        assert_eq!(home_package(output).as_deref(), Some("com.google.android.apps.nexuslauncher"));
        assert_eq!(home_package("No activity found\n"), None);
    }

    #[test]
    fn reads_the_resumed_package_from_both_dump_forms() {
        let top = "  topResumedActivity=ActivityRecord{1a2b u0 com.android.settings/.Settings t5}\n";
        let legacy = "  mResumedActivity: ActivityRecord{1a2b u0 com.example.app/.Main t7}\n";

        assert_eq!(resumed_package(top).as_deref(), Some("com.android.settings"));
        assert_eq!(resumed_package(legacy).as_deref(), Some("com.example.app"));
        assert_eq!(resumed_package(""), None);
    }
}
