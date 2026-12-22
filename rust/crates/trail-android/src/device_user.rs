//! The Android user the shell commands that target an app act on.
//!
//! `adb shell` runs as the `shell` user, which Android lets act only on a user it is allowed to
//! cross into. A phone with a second running user (Samsung Secure Folder is user 150, a work
//! profile is another) answers every package command without `--user` with `SecurityException:
//! Shell does not have permission to access user 150`. Naming the device's current user in every
//! package and activity command avoids the cross-user check.

use std::collections::HashMap;
use std::path::Path;
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

use crate::command::{AndroidCommand, CommandRunner};
use trail_logging::{Area, LogValue, Logger};

use crate::shell_command::{AndroidShellCommand, AndroidShellWord};

static LOG: Logger = Logger::new(Area::Android, "device");

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct AndroidDeviceUser {
    pub id: i64,
}

impl AndroidDeviceUser {
    /// The primary user; what an emulator or a phone without other users runs.
    pub const OWNER: Self = Self { id: 0 };

    /// `--user <current user>` for a script that runs on the device, where the user is read there
    /// (`am get-current-user`, user 0 when it prints nothing): for the one-round-trip probe
    /// scripts that cannot ask the host first.
    pub const DEVICE_SCRIPT_FLAG: &'static str = "--user \"$(am get-current-user 2>/dev/null || echo 0)\"";

    pub const fn new(id: i64) -> Self {
        Self { id }
    }

    /// `--user N` as two adb arguments (for `adb install`, `adb uninstall`).
    pub fn arguments(&self) -> Vec<String> {
        vec!["--user".to_owned(), self.id.to_string()]
    }

    /// `--user N` as shell words, built here so no caller writes the flag by hand.
    pub fn words(&self) -> Vec<AndroidShellWord> {
        vec!["--user".into(), AndroidShellWord::Literal(self.id.to_string())]
    }

    /// `am get-current-user` prints the id and a newline; anything else is not an id.
    pub fn parse(output: &str) -> Option<Self> {
        let text = output.trim();
        if text.is_empty() || !text.bytes().all(|byte| byte.is_ascii_digit()) {
            return None;
        }
        // Only digits, so the one failure left is a number too large to be a user.
        text.parse().ok().map(Self::new)
    }

    /// Asks the device for its current user; `None` when it cannot answer (the cause goes to the
    /// debug log).
    pub async fn query<R: CommandRunner + ?Sized>(adb_path: &Path, serial: &str, runner: &R) -> Option<Self> {
        let mut arguments = vec!["-s".to_owned(), serial.to_owned()];
        arguments.extend(AndroidShellCommand::new(["am", "get-current-user"]).adb_arguments());
        match runner.run(AndroidCommand::new(adb_path, arguments), Duration::from_secs(5)).await {
            Ok(result) => {
                if !result.termination.succeeded() {
                    LOG.debug(
                        "android_current_user_failed",
                        &[("termination", LogValue::private(format!("{:?}", result.termination)))],
                    );
                    return None;
                }
                let user = Self::parse(&result.standard_output);
                if user.is_none() {
                    LOG.debug(
                        "android_current_user_malformed",
                        &[("outputBytes", LogValue::public(result.standard_output.len()))],
                    );
                }
                user
            }
            Err(error) => {
                LOG.debug("android_current_user_error", &[("error", LogValue::private(error))]);
                None
            }
        }
    }

    /// The current user, or the primary user (what a command without the flag runs as) when the
    /// device cannot say.
    pub async fn resolve<R: CommandRunner + ?Sized>(adb_path: &Path, serial: &str, runner: &R) -> Self {
        Self::query(adb_path, serial, runner).await.unwrap_or(Self::OWNER)
    }
}

/// Resolves the device's current user once per serial and keeps the answer for the life of its
/// owner (a provider is Session-scoped, so a user switch lands with the next Session). A failed
/// query is not kept: the next command asks again instead of pinning user 0.
#[derive(Debug, Default)]
pub struct AndroidDeviceUserResolver {
    users_by_serial: Mutex<HashMap<String, AndroidDeviceUser>>,
}

impl AndroidDeviceUserResolver {
    pub fn new() -> Self {
        Self::default()
    }

    pub async fn current<R: CommandRunner + ?Sized>(
        &self,
        adb_path: &Path,
        serial: &str,
        runner: &R,
    ) -> AndroidDeviceUser {
        let known = self.users_by_serial.lock().unwrap_or_else(PoisonError::into_inner).get(serial).copied();
        if let Some(known) = known {
            return known;
        }
        let Some(user) = AndroidDeviceUser::query(adb_path, serial, runner).await else {
            return AndroidDeviceUser::OWNER;
        };
        self.users_by_serial.lock().unwrap_or_else(PoisonError::into_inner).insert(serial.to_owned(), user);
        user
    }
}
