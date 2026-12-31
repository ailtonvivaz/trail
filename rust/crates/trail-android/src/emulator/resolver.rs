//! Resolves the ephemeral adb serial of one stable Android Emulator device id.
//!
//! Resolution fails closed: every visible emulator must be correlated before uniqueness can be
//! proven, and a Session boot fence is checked against the kernel boot identity immediately before
//! the instance is returned.

use std::path::{Path, PathBuf};
use std::time::Duration;

use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode};

use super::discovery::{
    AdbDeviceRecord, BootCompletion, boot_completion, parse_adb_devices, parse_avd_name, parse_boot_identity,
};
use super::silent::SilentEmulators;
use crate::command::{AndroidCommand, CommandRunner};
use crate::running_instance::AndroidRunningInstance;

use crate::log::{DEVICE as LOG, error_field};

pub const DEFAULT_COMMAND_TIMEOUT: Duration = Duration::from_secs(15);

pub struct EmulatorInstanceResolver<R> {
    adb_path: PathBuf,
    runner: R,
    command_timeout: Duration,
    silent: SilentEmulators,
}

fn avd_name_of(device_id: &DeviceId) -> Result<&str, TrailError> {
    if device_id.namespace() != DeviceNamespace::AndroidEmulator {
        return Err(TrailError::new(
            TrailErrorCode::DeviceNotFound,
            "The device does not belong to the Android Emulator adapter.",
        )
        .detail("deviceId", device_id.as_str()));
    }
    Ok(device_id.native_identifier())
}

fn ambiguous(device_id: &DeviceId, matches: &[AdbDeviceRecord]) -> TrailError {
    let mut serials: Vec<&str> = matches.iter().map(|record| record.serial.as_str()).collect();
    serials.sort_unstable();
    TrailError::new(TrailErrorCode::DeviceAmbiguous, "Multiple Android Emulator instances match the requested AVD.")
        .detail("deviceId", device_id.as_str())
        .detail("serials", serials.join(","))
}

fn transport_unavailable(message: &str, source: &str, serial: Option<&str>) -> TrailError {
    let error =
        TrailError::new(TrailErrorCode::HostTransportUnavailable, message).retryable(true).detail("source", source);
    match serial {
        Some(serial) => error.detail("serial", serial),
        None => error,
    }
}

impl<R: CommandRunner> EmulatorInstanceResolver<R> {
    pub fn new(adb_path: impl Into<PathBuf>, runner: R) -> Self {
        Self {
            adb_path: adb_path.into(),
            runner,
            command_timeout: DEFAULT_COMMAND_TIMEOUT,
            silent: SilentEmulators::default(),
        }
    }

    pub fn with_command_timeout(mut self, timeout: Duration) -> Self {
        self.command_timeout = timeout;
        self
    }

    /// Shares the Emulators known to be silent: they are named without asking them.
    pub fn with_silent(mut self, silent: SilentEmulators) -> Self {
        self.silent = silent;
        self
    }

    pub fn adb_path(&self) -> &Path {
        &self.adb_path
    }

    pub fn runner(&self) -> &R {
        &self.runner
    }

    pub async fn resolve(
        &self,
        device_id: &DeviceId,
        expected_boot_identity: Option<&str>,
    ) -> Result<AndroidRunningInstance, TrailError> {
        let avd_name = avd_name_of(device_id)?;
        let mut matches = Vec::new();
        for record in self.emulators().await? {
            let output = self.avd_name_output(&record.serial).await?;
            let name = parse_avd_name(&output).ok_or_else(|| {
                transport_unavailable(
                    "ADB returned an invalid Android Emulator AVD identity.",
                    "adb emu avd name",
                    Some(&record.serial),
                )
            })?;
            if name == avd_name {
                matches.push(record);
            }
        }
        let record = match matches.as_slice() {
            [] => {
                return Err(TrailError::new(
                    TrailErrorCode::DeviceNotFound,
                    "No running Android Emulator instance matches the requested AVD.",
                )
                .detail("deviceId", device_id.as_str()));
            }
            [record] => record,
            _ => return Err(ambiguous(device_id, &matches)),
        };
        let serial = record.serial.as_str();
        let not_ready = |message: &str| {
            TrailError::new(TrailErrorCode::DeviceNotReady, message)
                .retryable(true)
                .detail("deviceId", device_id.as_str())
                .detail("serial", serial)
        };
        if record.sole_state() != Some("device") {
            return Err(not_ready("The Android Emulator instance is not ready for commands.")
                .detail("adbStates", record.states.join(",")));
        }

        let output = self
            .execute(
                &["-s", serial, "shell", "getprop", "sys.boot_completed"],
                "adb shell getprop sys.boot_completed",
                Some(serial),
            )
            .await?;
        let mut completion = boot_completion(&output);
        if completion == BootCompletion::Unknown {
            let legacy = self
                .execute(
                    &["-s", serial, "shell", "getprop", "dev.bootcomplete"],
                    "adb shell getprop dev.bootcomplete",
                    Some(serial),
                )
                .await?;
            completion = boot_completion(&legacy);
        }
        if completion != BootCompletion::Complete {
            return Err(not_ready("The Android Emulator has not completed booting."));
        }

        let output = self
            .execute(
                &["-s", serial, "shell", "cat", "/proc/sys/kernel/random/boot_id"],
                "adb shell cat /proc/sys/kernel/random/boot_id",
                Some(serial),
            )
            .await?;
        let boot_identity = parse_boot_identity(&output)
            .ok_or_else(|| not_ready("The Android Emulator boot instance could not be identified."))?;
        if let Some(expected) = expected_boot_identity.map(str::to_lowercase)
            && expected != boot_identity
        {
            return Err(TrailError::new(
                TrailErrorCode::DeviceChanged,
                "The Android Emulator boot identity changed before Session setup.",
            )
            .retryable(true)
            .detail("deviceId", device_id.as_str())
            .detail("serial", serial)
            .detail("expectedBootIdentity", expected)
            .detail("actualBootIdentity", boot_identity));
        }
        Ok(AndroidRunningInstance { device_id: device_id.clone(), serial: serial.to_owned(), boot_identity })
    }

    /// Only the ephemeral adb serial a lifecycle command needs. Unlike [`Self::resolve`], it
    /// accepts an emulator that is still booting, or whose guest adb cannot reach (`offline`): the
    /// emulator's own console answers `emu` commands without the guest, so a guest that hangs can
    /// still be stopped.
    pub async fn resolve_lifecycle_serial(&self, device_id: &DeviceId) -> Result<String, TrailError> {
        let avd_name = avd_name_of(device_id)?;
        let mut matches = Vec::new();
        for record in self.emulators().await? {
            let output = match self.avd_name_output(&record.serial).await {
                Ok(output) => output,
                Err(error) if record.sole_state() != Some("device") => {
                    // adb keeps listing an emulator for a moment after its process ends.
                    LOG.debug("an unavailable emulator did not say its AVD", &[error_field(&error)]);
                    continue;
                }
                Err(error) => return Err(error),
            };
            if parse_avd_name(&output).as_deref() == Some(avd_name) {
                matches.push(record);
            }
        }
        match matches.as_slice() {
            [] => Err(TrailError::new(
                TrailErrorCode::DeviceNotFound,
                "No running Android Emulator instance answers for the requested AVD.",
            )
            .retryable(true)
            .detail("deviceId", device_id.as_str())),
            [record] => Ok(record.serial.clone()),
            _ => Err(ambiguous(device_id, &matches)),
        }
    }

    async fn emulators(&self) -> Result<Vec<AdbDeviceRecord>, TrailError> {
        parse_adb_devices(&self.execute(&["devices", "-l"], "adb devices -l", None).await?)
    }

    async fn avd_name_output(&self, serial: &str) -> Result<String, TrailError> {
        let arguments = ["-s", serial, "emu", "avd", "name"];
        let asked = self.execute(&arguments, "adb emu avd name", Some(serial));
        self.silent.ask(serial, asked).await.unwrap_or_else(Ok)
    }

    async fn execute(&self, arguments: &[&str], source: &str, serial: Option<&str>) -> Result<String, TrailError> {
        let command = AndroidCommand::new(&self.adb_path, arguments.iter().copied());
        match self.runner.run(command, self.command_timeout).await {
            Ok(result) if result.termination.succeeded() => Ok(result.standard_output),
            Ok(_) => Err(transport_unavailable("An ADB instance-resolution command failed.", source, serial)),
            Err(error) => {
                LOG.debug("adb instance-resolution command not run", &[error_field(&error)]);
                Err(transport_unavailable("An ADB instance-resolution command could not be executed.", source, serial))
            }
        }
    }
}
