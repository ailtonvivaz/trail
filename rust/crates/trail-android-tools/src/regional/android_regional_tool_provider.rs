//! Language, region, time zone and time of an Android device, emulator or physical.
//!
//! Languages go through the Runner (it holds the permission to write the system locales); the time
//! zone and the clock through `adb shell`, whose shell identity may set both. Everything applies
//! live: no home screen restart and no app reopening. Android takes the region from the first
//! language, so the region is never changed on its own (`RegionalValidation` refuses it).

use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use async_trait::async_trait;
use trail_android::{AndroidRunningInstance, AndroidShell};
use trail_android_runner::AndroidRunnerRegionalToolsConnection;
use trail_base::{DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DiagnosticField, SafeDiagnostic};
use trail_logging::{Area, LogValue, Logger};
use trail_tools::{
    RegionalCapabilities, RegionalChanges, RegionalClock, RegionalProviderOutcome, RegionalSettings, RegionalSupport,
    RegionalTimeMode, RegionalTimeZone, RegionalToolProvider, RegionalValidation, ToolCapabilityAvailability,
    ToolCapabilityId, ToolCapabilityStatus, ToolOperationAvailability, ToolSessionContext,
};

use crate::backing::{AndroidToolsBacking, AndroidToolsPlatform};

static LOG: Logger = Logger::new(Area::Android, "regional");

/// Shell separator between the four reads; a line no setting or property prints.
pub(crate) const REGIONAL_READ_SEPARATOR: &str = "@@trail@@";

/// One shell call for the four reads: auto zone, auto time, zone property, epoch seconds.
pub(crate) fn regional_read_script() -> String {
    ["settings get global auto_time_zone", "settings get global auto_time", "getprop persist.sys.timezone", "date +%s"]
        .join(&format!("; echo {REGIONAL_READ_SEPARATOR}; "))
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RegionalShellEnvironment {
    pub auto_time_zone: bool,
    pub auto_time: bool,
    pub time_zone: String,
    pub device_time: SystemTime,
}

#[async_trait]
impl<P: AndroidToolsPlatform> RegionalToolProvider for AndroidToolsBacking<P> {
    async fn regional_settings(&self, context: &ToolSessionContext) -> TrailResult<RegionalSettings> {
        self.validate(context)?;
        let raw_locales = context
            .access
            .with_platform_connection(|connection: Arc<dyn AndroidRunnerRegionalToolsConnection>| async move {
                connection.read_locales().await
            })
            .await?;
        let (languages, region) = languages_and_region(&raw_locales);
        let base = if self.platform.namespace() == DeviceNamespace::AndroidDevice {
            RegionalCapabilities::android_device()
        } else {
            RegionalCapabilities::android_emulator()
        };
        let supported = self.regional_support(context).await;
        let instance = self.require_instance(context).await?;
        let output = self.run_regional_shell(&regional_read_script(), &instance, "regional.read", context).await?;
        let environment = parse_regional_environment(&output)?;
        Ok(RegionalSettings {
            languages,
            region,
            time_zone: if environment.auto_time_zone {
                RegionalTimeZone::Automatic
            } else {
                RegionalTimeZone::Identifier(environment.time_zone.clone())
            },
            effective_time_zone: environment.time_zone,
            clock: if environment.auto_time {
                RegionalClock::new(RegionalTimeMode::Automatic, None)?
            } else {
                RegionalClock::new(RegionalTimeMode::Manual, Some(environment.device_time))?
            },
            device_time: environment.device_time,
            capabilities: base.with(supported),
        })
    }

    fn validate_regional_changes(&self, changes: &RegionalChanges, _current: &RegionalSettings) -> TrailResult<()> {
        validated_regional_script(changes).map(|_| ())
    }

    async fn apply_regional_changes(
        &self,
        changes: &RegionalChanges,
        _current: &RegionalSettings,
        context: &ToolSessionContext,
    ) -> TrailResult<RegionalProviderOutcome> {
        self.validate(context)?;
        // Built before anything runs, so a bad zone or clock refuses the whole change.
        let script = validated_regional_script(changes)?;
        let instance = self.require_instance(context).await?;
        let device = || ("device", LogValue::id(context.device_id().as_str()));
        if let Some(languages) = changes.languages.clone() {
            let applied = context
                .access
                .with_platform_connection(|connection: Arc<dyn AndroidRunnerRegionalToolsConnection>| async move {
                    connection.write_locales(languages).await
                })
                .await?;
            LOG.debug("Device locales after the write", &[device(), ("locales", LogValue::private(applied.join(",")))]);
        }
        if let Some(script) = script {
            self.run_regional_shell(&script, &instance, "regional.write", context).await?;
        }
        self.verify_environment_boot_fence(&instance, "regional.write", context).await?;
        LOG.info(
            "Applied regional change",
            &[
                device(),
                ("languages", LogValue::public(changes.languages.is_some())),
                ("timeZone", LogValue::public(changes.time_zone.is_some())),
                ("clock", LogValue::public(changes.clock.is_some())),
            ],
        );
        Ok(RegionalProviderOutcome { restarted_home_screen: false })
    }
}

impl<P: AndroidToolsPlatform> AndroidToolsBacking<P> {
    pub fn regional_capability(&self, runner_ready: bool) -> ToolCapabilityAvailability {
        let diagnostic = if self.adb_executable_path.is_none() {
            Some(self.host_tool_diagnostic.clone().unwrap_or_else(|| {
                SafeDiagnostic::new(
                    "android_adb_unavailable",
                    "ADB is unavailable for Android time zone and time.",
                    vec![DiagnosticField::new("providerId", self.id())],
                )
            }))
        } else if !runner_ready {
            Some(SafeDiagnostic::new(
                "android_regional_runner_unavailable",
                "The active Android Session does not expose the Runner language capability.",
                vec![
                    DiagnosticField::new("providerId", self.id()),
                    DiagnosticField::new("capability", ToolCapabilityId::Regional.as_str()),
                ],
            ))
        } else {
            None
        };
        let status = if diagnostic.is_none() { ToolCapabilityStatus::Ready } else { ToolCapabilityStatus::Unavailable };
        ToolCapabilityAvailability::new(
            ToolCapabilityId::Regional,
            status,
            ["get", "set"].map(|id| ToolOperationAvailability::new(id, status, diagnostic.clone())).to_vec(),
            diagnostic,
        )
    }

    /// What the device itself offers, so the pickers list nothing it refuses. Android takes the
    /// region from the first language, hence no `regions` or `language_regions`. A Runner that
    /// predates the call (or a failed read) leaves the lists out: the read of the settings must
    /// not fail for a picker's sake.
    async fn regional_support(&self, context: &ToolSessionContext) -> Option<RegionalSupport> {
        let supported = context
            .access
            .with_platform_connection(|connection: Arc<dyn AndroidRunnerRegionalToolsConnection>| async move {
                connection.read_supported_regional().await
            })
            .await;
        match supported {
            Ok(supported) => Some(RegionalSupport {
                languages: Some(supported.languages),
                time_zones: Some(supported.time_zones),
                ..RegionalSupport::default()
            }),
            Err(error) => {
                LOG.debug(
                    "Supported regional lists unavailable",
                    &[("device", LogValue::id(context.device_id().as_str())), ("error", LogValue::private(&error))],
                );
                None
            }
        }
    }

    /// Runs `script` in the device's shell. A failing command reports its own output: the shell's
    /// message ("Unknown time zone", a permission denial) is what the user can act on.
    async fn run_regional_shell(
        &self,
        script: &str,
        instance: &AndroidRunningInstance,
        operation: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<String> {
        let arguments = ["-s", instance.serial.as_str(), "shell", script].map(str::to_owned).to_vec();
        let result = self.run_environment_adb(arguments, operation, context, 64 * 1024, false).await?;
        if result.termination.succeeded() {
            return Ok(result.standard_output);
        }
        LOG.debug(
            "Regional shell command failed",
            &[
                ("operation", LogValue::private(operation)),
                ("termination", LogValue::private(format_args!("{:?}", result.termination))),
                ("stderr", LogValue::private(&result.standard_error)),
            ],
        );
        let output: String = result.standard_error.chars().chain(result.standard_output.chars()).take(300).collect();
        Err(TrailError::new(
            TrailErrorCode::HostTransportUnavailable,
            format!("The Android shell could not complete the {operation} command."),
        )
        .retryable(true)
        .detail("deviceId", context.device_id().as_str())
        .detail("operation", operation)
        .detail("output", output))
    }
}

/// What an Android device refuses of `changes` before anything runs (the region, a bad zone or
/// clock), and the shell script for the rest. The apply and the preview share it.
pub(crate) fn validated_regional_script(changes: &RegionalChanges) -> TrailResult<Option<String>> {
    if changes.region.is_some() {
        return Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "Android takes the region from the first language; change the language instead.",
        )
        .detail("capability", ToolCapabilityId::Regional.as_str()));
    }
    regional_write_script(changes)
}

/// The shell script for the time zone and clock of `changes` (`None` when they carry none).
/// Joined with `&&`: a failed step stops the rest.
pub(crate) fn regional_write_script(changes: &RegionalChanges) -> TrailResult<Option<String>> {
    let mut steps = Vec::new();
    match &changes.time_zone {
        Some(RegionalTimeZone::Automatic) => steps.push("settings put global auto_time_zone 1".to_owned()),
        Some(RegionalTimeZone::Identifier(identifier)) => {
            // The identifier ends inside a shell string: only a known zone gets there.
            let zone = RegionalValidation::validated_time_zone(identifier)?;
            if !zone.chars().all(|c| c.is_ascii_alphanumeric() || "_+-/".contains(c)) {
                return Err(TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "The time zone is not a known IANA time zone.",
                )
                .detail("timeZone", identifier));
            }
            steps.push("settings put global auto_time_zone 0".to_owned());
            steps.push(format!("cmd alarm set-timezone {}", AndroidShell::quote(&zone)));
        }
        None => {}
    }
    if let Some(clock) = &changes.clock {
        match clock.mode {
            RegionalTimeMode::Automatic => steps.push("settings put global auto_time 1".to_owned()),
            RegionalTimeMode::Manual => {
                let Some(custom_time) = clock.custom_time else {
                    return Err(TrailError::new(
                        TrailErrorCode::InvalidArgument,
                        "This time mode needs a custom time.",
                    ));
                };
                let milliseconds = match custom_time.duration_since(UNIX_EPOCH) {
                    Ok(after) => (after.as_secs_f64() * 1000.0).round() as i64,
                    Err(before) => -((before.duration().as_secs_f64() * 1000.0).round() as i64),
                };
                steps.push("settings put global auto_time 0".to_owned());
                // A device that refuses the clock (an OEM without the shell's SET_TIME) goes back
                // to network time instead of staying on a manual clock nobody set; the change
                // fails.
                steps.push(format!(
                    "{{ cmd alarm set-time {milliseconds} || {{ settings put global auto_time 1; false; }}; }}"
                ));
            }
            RegionalTimeMode::StatusBar | RegionalTimeMode::Application => {
                return Err(TrailError::new(
                    TrailErrorCode::CapabilityUnavailable,
                    "This device does not take that time mode.",
                )
                .detail("mode", clock.mode.as_str()));
            }
        }
    }
    Ok((!steps.is_empty()).then(|| steps.join(" && ")))
}

pub(crate) fn parse_regional_environment(output: &str) -> TrailResult<RegionalShellEnvironment> {
    let parts: Vec<&str> = output.split(REGIONAL_READ_SEPARATOR).map(str::trim).collect();
    let time = match parts.as_slice() {
        [_, _, _, seconds] => seconds
            .parse::<f64>()
            .ok()
            .and_then(|seconds| Duration::try_from_secs_f64(seconds).ok())
            .and_then(|since| UNIX_EPOCH.checked_add(since)),
        _ => None,
    };
    let Some(device_time) = time else {
        return Err(TrailError::new(
            TrailErrorCode::ProtocolMismatch,
            "The Android shell answered the language and time read in an unexpected form.",
        )
        .detail("output", output.chars().take(200).collect::<String>()));
    };
    let mut time_zone = parts[2].to_owned();
    if time_zone.is_empty() {
        LOG.debug("The device has no persist.sys.timezone; reporting UTC", &[]);
        time_zone = "UTC".to_owned();
    }
    Ok(RegionalShellEnvironment {
        auto_time_zone: automatic_setting(parts[0], "auto_time_zone"),
        auto_time: automatic_setting(parts[1], "auto_time"),
        time_zone,
        device_time,
    })
}

/// `settings get` prints `null` for a setting never written; Android's default is automatic.
fn automatic_setting(value: &str, name: &str) -> bool {
    match value {
        "1" => true,
        "0" => false,
        _ => {
            LOG.debug(
                "A setting is unset or unreadable; treating it as automatic",
                &[("setting", LogValue::private(name)), ("value", LogValue::private(value))],
            );
            true
        }
    }
}

/// Drops BCP 47 extension and private-use subtags (`pt-BR-u-mu-celsius` becomes `pt-BR`): Android
/// reports them, `RegionalValidation` does not take them.
pub(crate) fn stripping_locale_extensions(tag: &str) -> String {
    let subtags: Vec<&str> = tag.split(['-', '_']).filter(|subtag| !subtag.is_empty()).collect();
    // Index 0 is the language; a singleton after it starts the extensions.
    match subtags.iter().skip(1).position(|subtag| subtag.chars().count() == 1) {
        Some(position) => subtags[..=position].join("-"),
        None => tag.to_owned(),
    }
}

/// The device's locales, normalized (an invalid one is skipped), and the region of the first.
pub(crate) fn languages_and_region(raw: &[String]) -> (Vec<String>, Option<String>) {
    let mut languages: Vec<String> = Vec::new();
    for language in raw {
        match RegionalValidation::normalized_language(&stripping_locale_extensions(language)) {
            Ok(normalized) => {
                if !languages.contains(&normalized) {
                    languages.push(normalized);
                }
            }
            Err(error) => LOG.debug(
                "Skipping a device locale Trail does not take",
                &[("locale", LogValue::private(language)), ("cause", LogValue::error(&error))],
            ),
        }
    }
    if languages.is_empty() {
        LOG.debug("No usable locale on the device; reporting English", &[]);
        languages.push("en".to_owned());
    }
    let region = languages[0]
        .split(['-', '_'])
        .skip(1)
        .find(|subtag| {
            (subtag.len() == 2 && subtag.bytes().all(|b| b.is_ascii_alphabetic()))
                || (subtag.len() == 3 && subtag.bytes().all(|b| b.is_ascii_digit()))
        })
        .map(str::to_ascii_uppercase);
    (languages, region)
}
