//! The adb commands of the network tool: properties, the global proxy, process ids and the boot
//! fence.

use std::path::PathBuf;
use std::time::Duration;

use trail_android::command::{AndroidCommand, CommandError, CommandResult, CommandRunner, SharedCommandRunner};
use trail_android::{AndroidRunningInstance, AndroidShell};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;

use super::LOG;

const OUTPUT_LIMIT_BYTES: usize = 1024 * 1024;

pub(super) struct AndroidNetworkDevice {
    pub(super) adb_path: PathBuf,
    pub(super) command_runner: SharedCommandRunner,
    pub(super) timeout: Duration,
}

impl AndroidNetworkDevice {
    pub(super) async fn run(&self, command: AndroidCommand) -> Result<CommandResult, CommandError> {
        self.command_runner.run(command, self.timeout).await
    }

    pub(super) fn adb_command(&self, instance: &AndroidRunningInstance, arguments: &[&str]) -> AndroidCommand {
        let all = ["-s", instance.serial.as_str()].into_iter().chain(arguments.iter().copied());
        let mut command = AndroidCommand::new(&self.adb_path, all);
        command.output_limit_bytes = OUTPUT_LIMIT_BYTES;
        command
    }

    /// `sh -c` with the whole script as one word of the device shell.
    pub(super) fn shell_command(&self, instance: &AndroidRunningInstance, script: &str) -> AndroidCommand {
        self.adb_command(instance, &["shell", "sh", "-c", &AndroidShell::quote(script)])
    }

    pub(super) async fn run_allowing_native_failure(
        &self,
        command: AndroidCommand,
        operation: &str,
        instance: &AndroidRunningInstance,
    ) -> TrailResult<CommandResult> {
        self.run(command).await.map_err(|error| {
            LOG.debug(
                "Android Network command could not be executed",
                &[
                    ("device", LogValue::public(instance.device_id.clone())),
                    ("operation", LogValue::private(operation)),
                    ("error", LogValue::error(&error)),
                ],
            );
            transport_error(operation, instance)
        })
    }

    pub(super) async fn require_success(
        &self,
        command: AndroidCommand,
        operation: &str,
        instance: &AndroidRunningInstance,
    ) -> TrailResult<CommandResult> {
        let result = self.run_allowing_native_failure(command, operation, instance).await?;
        if !result.termination.succeeded() {
            LOG.debug(
                "Android Network command returned a native failure",
                &[
                    ("device", LogValue::public(instance.device_id.clone())),
                    ("operation", LogValue::private(operation)),
                    ("termination", LogValue::private(format_args!("{:?}", result.termination))),
                ],
            );
            return Err(transport_error(operation, instance));
        }
        Ok(result)
    }

    pub(super) async fn adb(
        &self,
        instance: &AndroidRunningInstance,
        arguments: &[&str],
        operation: &str,
    ) -> TrailResult<CommandResult> {
        self.require_success(self.adb_command(instance, arguments), operation, instance).await
    }

    pub(super) async fn shell_script(
        &self,
        script: &str,
        operation: &str,
        instance: &AndroidRunningInstance,
    ) -> TrailResult<CommandResult> {
        self.require_success(self.shell_command(instance, script), operation, instance).await
    }

    pub(super) async fn best_effort_shell_script(
        &self,
        script: &str,
        operation: &str,
        instance: &AndroidRunningInstance,
    ) {
        if let Err(error) = self.shell_script(script, operation, instance).await {
            LOG.debug(
                "Best-effort Android Network cleanup failed",
                &[
                    ("device", LogValue::public(instance.device_id.clone())),
                    ("operation", LogValue::private(operation)),
                    ("error", LogValue::error(&error)),
                ],
            );
        }
    }

    pub(super) async fn api_level(&self, instance: &AndroidRunningInstance) -> TrailResult<u32> {
        let result = self.adb(instance, &["shell", "getprop", "ro.build.version.sdk"], "network.api-level").await?;
        match result.standard_output.trim().parse::<u32>() {
            Ok(level) if level > 0 => Ok(level),
            _ => Err(TrailError::new(TrailErrorCode::DeviceNotReady, "The Android API level could not be determined.")
                .retryable(true)
                .detail("deviceId", instance.device_id.as_str())),
        }
    }

    pub(super) async fn image_flavor_best_effort(&self, instance: &AndroidRunningInstance) -> String {
        let mut values = Vec::new();
        for property in ["ro.build.flavor", "ro.product.name", "ro.product.system.name"] {
            match self.adb(instance, &["shell", "getprop", property], "network.image-flavor").await {
                Ok(result) => {
                    let value = result.standard_output.trim();
                    if !value.is_empty() {
                        values.push(value.to_owned());
                    }
                }
                Err(error) => LOG.debug(
                    "Android image flavor probe failed; continuing with the proven ADB-root check",
                    &[
                        ("device", LogValue::public(instance.device_id.clone())),
                        ("property", LogValue::private(property)),
                        ("error", LogValue::error(&error)),
                    ],
                ),
            }
        }
        values.join(" ")
    }

    /// The global HTTP proxy as it is set now; `None` when there is none.
    pub(super) async fn read_proxy(&self, instance: &AndroidRunningInstance) -> TrailResult<Option<String>> {
        let arguments = ["shell", "settings", "get", "global", "http_proxy"];
        let result = self.adb(instance, &arguments, "network.proxy-read").await?;
        let value = result.standard_output.trim();
        Ok((!value.is_empty() && value != "null").then(|| value.to_owned()))
    }

    pub(super) async fn put_proxy(&self, proxy: &str, instance: &AndroidRunningInstance) -> TrailResult<()> {
        let word = AndroidShell::quote_unless_plain(proxy);
        let arguments = ["shell", "settings", "put", "global", "http_proxy", word.as_str()];
        self.adb(instance, &arguments, "network.proxy-configure").await.map(drop)
    }

    /// Deletes the setting and writes `:0` (which the running system applies at once), then reads
    /// it back: either step may fail as long as no proxy remains.
    pub(super) async fn clear_proxy_setting(&self, instance: &AndroidRunningInstance) -> TrailResult<()> {
        let delete: &[&str] = &["shell", "settings", "delete", "global", "http_proxy"];
        let reset: &[&str] = &["shell", "settings", "put", "global", "http_proxy", ":0"];
        for (step, arguments) in [("delete", delete), ("reset", reset)] {
            match self.run(self.adb_command(instance, arguments)).await {
                Ok(result) if result.termination.succeeded() => {}
                Ok(_) => LOG.debug(
                    "Android global proxy clear step returned a native failure",
                    &[("device", LogValue::public(instance.device_id.clone())), ("step", LogValue::private(step))],
                ),
                Err(error) => LOG.debug(
                    "Android global proxy clear step could not be executed",
                    &[
                        ("device", LogValue::public(instance.device_id.clone())),
                        ("step", LogValue::private(step)),
                        ("error", LogValue::error(&error)),
                    ],
                ),
            }
        }
        match self.read_proxy(instance).await?.as_deref() {
            None | Some(":0") => Ok(()),
            Some(_) => Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The Android global HTTP proxy could not be cleared.",
            )
            .retryable(true)
            .detail("deviceId", instance.device_id.as_str())),
        }
    }

    pub(super) async fn application_pids(
        &self,
        application_id: &str,
        instance: &AndroidRunningInstance,
    ) -> TrailResult<Vec<String>> {
        let operation = "network.application-pids";
        let script = format!("pidof {} 2>/dev/null || true", AndroidShell::quote(application_id));
        let result = self.shell_script(&script, operation, instance).await?;
        parse_pids(&result.standard_output, operation, instance)
    }

    pub(super) async fn zygote_pids(&self, instance: &AndroidRunningInstance) -> TrailResult<Vec<String>> {
        let operation = "network.zygote-pids";
        let result = self.shell_script("pidof zygote zygote64 2>/dev/null || true", operation, instance).await?;
        parse_pids(&result.standard_output, operation, instance)
    }

    pub(super) async fn require_boot_fence(
        &self,
        instance: &AndroidRunningInstance,
        operation: &str,
    ) -> TrailResult<()> {
        let result = self.adb(instance, &["shell", "cat", "/proc/sys/kernel/random/boot_id"], operation).await?;
        let observed = result.standard_output.trim().to_lowercase();
        let expected = instance.boot_identity.to_lowercase();
        if !observed.is_empty() && observed == expected {
            return Ok(());
        }
        Err(TrailError::new(
            TrailErrorCode::DeviceChanged,
            "The Android Emulator boot identity changed during Network work.",
        )
        .retryable(true)
        .detail("deviceId", instance.device_id.as_str())
        .detail("operation", operation)
        .detail("expectedBootIdentity", expected)
        .detail("actualBootIdentity", observed))
    }
}

fn parse_pids(output: &str, operation: &str, instance: &AndroidRunningInstance) -> TrailResult<Vec<String>> {
    let values: Vec<String> = output.split_whitespace().map(str::to_owned).collect();
    let valid = values
        .iter()
        .all(|value| value.bytes().all(|byte| byte.is_ascii_digit()) && value.parse::<i64>().is_ok_and(|pid| pid > 0));
    if valid {
        return Ok(values);
    }
    Err(TrailError::new(TrailErrorCode::HostTransportUnavailable, "ADB returned invalid Android process identifiers.")
        .retryable(true)
        .detail("deviceId", instance.device_id.as_str())
        .detail("operation", operation))
}

pub(super) fn transport_error(operation: &str, instance: &AndroidRunningInstance) -> TrailError {
    TrailError::new(TrailErrorCode::HostTransportUnavailable, "An Android Network native command failed.")
        .retryable(true)
        .detail("deviceId", instance.device_id.as_str())
        .detail("operation", operation)
}
