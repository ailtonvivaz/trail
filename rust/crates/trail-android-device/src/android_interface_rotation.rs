//! The rotation lock of a physical Android device, and how the user's own setting comes back.

use std::path::PathBuf;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use trail_android::command::{AndroidCommand, CommandRunner, SharedCommandRunner};
use trail_android::command_failure;
use trail_android::display_geometry_reader::surface_rotation_from_dumpsys_display;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceRotationLock, HeldOrientation};
use trail_runtime::DevicePhysicalOrientation;

/// What the user had before Trail's first change.
#[derive(Serialize, Deserialize)]
struct Settings {
    automatic: String,
    rotation: String,
}

/// The journal outlives a USB route and the daemon. Only remove it after restoring both settings.
#[derive(Clone)]
pub(crate) struct AndroidInterfaceRotation {
    pub journal: PathBuf,
    pub adb_path: PathBuf,
    pub transport_id: String,
    pub executor: SharedCommandRunner,
}

impl AndroidInterfaceRotation {
    pub async fn set(&self, orientation: DevicePhysicalOrientation) -> TrailResult<()> {
        let turns = match orientation.validated_held()? {
            DevicePhysicalOrientation::LandscapeLeft => 1,
            DevicePhysicalOrientation::PortraitUpsideDown => 2,
            DevicePhysicalOrientation::LandscapeRight => 3,
            _ => 0,
        };
        self.journal_original_settings().await?;
        self.lock(turns).await
    }

    /// The device's "rotate automatically" setting as the window manager has it now, and whether
    /// Trail changed it (a journal is waiting to be restored). A host read over adb: it answers
    /// before the Runner exists.
    pub async fn state(&self) -> TrailResult<DeviceRotationLock> {
        let output = self.shell(&["cmd", "window", "user-rotation"]).await?;
        let locked_turns = parse_user_rotation(&output)
            .ok_or_else(|| failure("Could not read the Android device’s rotation lock."))?;
        Ok(DeviceRotationLock {
            automatic: locked_turns.is_none(),
            changed_by_trail: self.journal.exists(),
            locked_turns,
        })
    }

    /// `true` gives the rotation back to the sensor (`free`). If Trail had changed the setting, the
    /// user choosing automatic rotation settles that debt: the journal is dropped, so ending the
    /// Session does not lock the device again at what the user had before Trail.
    /// `false` locks the interface at the rotation it has now, journaling the user's settings
    /// first; a device already locked (by the user or by Trail) is left as it is.
    pub async fn set_automatic(&self, automatic: bool) -> TrailResult<()> {
        if automatic {
            self.shell(&["cmd", "window", "user-rotation", "free"]).await?;
            if !self.state().await?.automatic {
                return Err(failure("Android did not turn automatic rotation on."));
            }
            return self.drop_journal();
        }
        if !self.state().await?.automatic {
            return Ok(());
        }
        let turns = self.current_turns().await?;
        self.journal_original_settings().await?;
        self.lock(turns).await?;
        if self.state().await?.locked_turns != Some(turns) {
            return Err(failure("Android did not lock the rotation."));
        }
        Ok(())
    }

    /// Hands the rotation back through the window manager that took it (`user-rotation`),
    /// read back from it: automatic rotation on again, or the user's own lock. The settings
    /// keys are the window manager's to keep; writing them directly raced it on the moto g54.
    pub async fn restore(&self) -> TrailResult<()> {
        if !self.journal.exists() {
            return Ok(());
        }
        let settings: Settings = std::fs::read(&self.journal)
            .and_then(|data| Ok(serde_json::from_slice(&data)?))
            .map_err(journal_failure)?;
        let expected = if settings.automatic == "1" {
            self.shell(&["cmd", "window", "user-rotation", "free"]).await?;
            "free".to_owned()
        } else {
            let turns = if settings.rotation == "null" { "0" } else { &settings.rotation };
            self.shell(&["cmd", "window", "user-rotation", "lock", turns]).await?;
            format!("lock {turns}")
        };
        if self.shell(&["cmd", "window", "user-rotation"]).await? != expected {
            return Err(failure("Android did not restore the original rotation setting."));
        }
        self.drop_journal()
    }

    async fn lock(&self, turns: i64) -> TrailResult<()> {
        self.shell(&["cmd", "window", "user-rotation", "lock", &turns.to_string()]).await.map(drop)
    }

    fn drop_journal(&self) -> TrailResult<()> {
        match std::fs::remove_file(&self.journal) {
            Err(error) if error.kind() != std::io::ErrorKind::NotFound => Err(journal_failure(error)),
            _ => Ok(()),
        }
    }

    /// The turn the interface has now (`Surface.ROTATION_*` of the default display).
    async fn current_turns(&self) -> TrailResult<i64> {
        let display = self.shell_with(&["dumpsys", "display"], 4 * 1_024 * 1_024).await?;
        surface_rotation_from_dumpsys_display(&display)
            .ok_or_else(|| failure("Could not read the Android device’s current rotation."))
    }

    /// The first change Trail makes writes the user's own settings to the journal; later changes
    /// keep that record.
    async fn journal_original_settings(&self) -> TrailResult<()> {
        if self.journal.exists() {
            return Ok(());
        }
        let automatic = self.shell(&["settings", "get", "system", "accelerometer_rotation"]).await?;
        let rotation = self.shell(&["settings", "get", "system", "user_rotation"]).await?;
        if !["null", "0", "1"].contains(&automatic.as_str())
            || !["null", "0", "1", "2", "3"].contains(&rotation.as_str())
        {
            return Err(failure("Could not read the Android device’s rotation settings."));
        }
        self.write_journal(&Settings { automatic, rotation }).map_err(journal_failure)
    }

    fn write_journal(&self, settings: &Settings) -> std::io::Result<()> {
        if let Some(folder) = self.journal.parent() {
            std::fs::create_dir_all(folder)?;
        }
        let staged = self.journal.with_extension(format!("{}.tmp", uuid::Uuid::new_v4()));
        std::fs::write(&staged, serde_json::to_vec(settings)?)?;
        std::fs::rename(staged, &self.journal)
    }

    async fn shell(&self, arguments: &[&str]) -> TrailResult<String> {
        self.shell_with(arguments, 4_096).await
    }

    async fn shell_with(&self, arguments: &[&str], output_limit_bytes: usize) -> TrailResult<String> {
        let transport = ["-t", self.transport_id.as_str(), "shell"];
        let mut command = AndroidCommand::new(&self.adb_path, transport.into_iter().chain(arguments.iter().copied()));
        command.output_limit_bytes = output_limit_bytes;
        let result = self
            .executor
            .run(command, Duration::from_secs(5))
            .await
            .map_err(|error| command_failure(&error, "android-interface-rotation"))?;
        if !result.termination.succeeded() {
            return Err(failure("Android rejected the rotation command."));
        }
        Ok(result.standard_output.trim().to_owned())
    }
}

/// What `cmd window user-rotation` prints: `free` is `Some(None)`, `lock N` (N a
/// `Surface.ROTATION_*`, 0...3) is `Some(Some(N))`, anything else is `None`.
fn parse_user_rotation(output: &str) -> Option<Option<i64>> {
    let words: Vec<&str> = output.split_whitespace().collect();
    match words[..] {
        ["free"] => Some(None),
        ["lock", turns] => turns.parse().ok().filter(|turns| (0..=3).contains(turns)).map(Some),
        _ => None,
    }
}

fn failure(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::HostTransportUnavailable, message).retryable(true)
}

fn journal_failure(error: std::io::Error) -> TrailError {
    failure("The user's own rotation setting could not be kept or read on this computer.")
        .detail("cause", error.kind().to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_window_managers_rotation_is_read_as_free_or_locked() {
        assert_eq!(parse_user_rotation("free\n"), Some(None));
        assert_eq!(parse_user_rotation("lock 3"), Some(Some(3)));
        for other in ["", "lock", "lock 4", "lock -1", "lock x", "free 1"] {
            assert_eq!(parse_user_rotation(other), None, "{other}");
        }
    }
}

#[cfg(test)]
#[path = "android_interface_rotation/lock_tests.rs"]
mod lock_tests;
