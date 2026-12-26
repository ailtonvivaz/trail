//! Android's side (emulator and physical device) of the shared accessibility settings.

use std::path::PathBuf;
use std::time::Duration;

use trail_android::command::{AndroidCommand, CommandResult, CommandRunner, SharedCommandRunner};
use trail_android::{AndroidAccessibilityRestore, AndroidRunningInstance, AndroidSettingRestoreOperation};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};
use trail_tools::{
    AccessibilitySettingDescriptor, AccessibilitySettingKey as Key, AccessibilitySettingKind,
    AccessibilitySettingMutationPayload, AccessibilitySettingState, AccessibilitySettingsCatalog,
    AccessibilitySettingsPayload, AccessibilitySettingsReadMode,
};

use super::android_accessibility_settings_batch::{ParsedBatch, mutation_script, read_probes, read_script, section};
use super::android_display_steps::{
    display_sizes, font_scale, parse_display_density, parse_physical_minimum_dimension, text_size, text_sizes,
};

static LOG: Logger = Logger::new(Area::Android, "accessibility");

const READ_OPERATION: &str = "accessibility-settings.read";
const MUTATE_OPERATION: &str = "accessibility-settings.mutate";

/// The shared settings Android has, in canonical order. Reduce transparency and button shapes are
/// iOS-only and are absent, never reported as unsupported.
pub const PLATFORM_KEYS: [Key; 8] = [
    Key::Appearance,
    Key::TextSize,
    Key::DisplaySize,
    Key::BoldText,
    Key::IncreaseContrast,
    Key::ReduceMotion,
    Key::InvertColors,
    Key::ColorFilter,
];

const COLOR_FILTERS: [(&str, &str); 4] =
    [("grayscale", "0"), ("protanopia", "11"), ("deuteranopia", "12"), ("tritanopia", "13")];

/// One setting as the device holds it natively, with what puts it back.
#[derive(Debug, Clone)]
pub struct AndroidAccessibilityNativeSettingSnapshot {
    pub key: Key,
    pub semantic_state: AccessibilitySettingState,
    restore_operations: Vec<AndroidSettingRestoreOperation>,
    /// The steps the device offered when the snapshot was read, and its physical density: they
    /// validate and build a change but are not part of the native state compared on restore.
    descriptor: Option<AccessibilitySettingDescriptor>,
    physical_density: Option<i64>,
}

impl PartialEq for AndroidAccessibilityNativeSettingSnapshot {
    fn eq(&self, other: &Self) -> bool {
        self.key == other.key
            && self.semantic_state == other.semantic_state
            && self.restore_operations == other.restore_operations
    }
}

impl Eq for AndroidAccessibilityNativeSettingSnapshot {}

impl AndroidAccessibilityNativeSettingSnapshot {
    /// What the restore ledger stores for this setting (physical device).
    pub fn ledger_restore(&self) -> AndroidAccessibilityRestore {
        AndroidAccessibilityRestore::new(self.key.as_str(), self.restore_operations.clone())
    }
}

/// adb serials are ephemeral, so every batch is fenced to the boot identity resolved for the owning
/// Session. Reads use one remote shell round trip; changes prove the fence before touching the
/// device and again before reporting a known outcome.
#[derive(Clone)]
pub struct AndroidAccessibilitySettingsController {
    adb_path: PathBuf,
    command_runner: SharedCommandRunner,
    command_timeout: Duration,
    serial: String,
    expected_boot_identity: String,
}

impl AndroidAccessibilitySettingsController {
    pub fn new(
        adb_path: impl Into<PathBuf>,
        command_runner: SharedCommandRunner,
        command_timeout: Duration,
        instance: &AndroidRunningInstance,
    ) -> Self {
        Self {
            adb_path: adb_path.into(),
            command_runner,
            command_timeout,
            serial: instance.serial.clone(),
            expected_boot_identity: instance.boot_identity.to_lowercase(),
        }
    }

    /// The device catalog: the platform's own steps, plus the current value when the device holds
    /// one between them (as Android Settings shows a custom display size), so the current value is
    /// always one of the steps and can be restored.
    pub fn catalog(
        text_sizes: &[String],
        display_sizes: &[String],
        physical_density: Option<i64>,
    ) -> Vec<AccessibilitySettingDescriptor> {
        use AccessibilitySettingKind::{Choice, Toggle};
        fn words(values: &[String]) -> Vec<&str> {
            values.iter().map(String::as_str).collect()
        }
        let row = |key, kind, accepted: &[&str], note: &str| {
            AccessibilitySettingDescriptor::new(key, kind, accepted, Some(note))
        };
        let on_off = ["on", "off"];
        let display_note = match physical_density {
            Some(density) => format!(
                "Android display density in dpi, as Settings > Display size offers it; {density} is the physical default."
            ),
            None => "Android display density in dpi, as Settings > Display size offers it.".to_owned(),
        };
        vec![
            row(
                Key::Appearance,
                Choice,
                &["light", "dark"],
                "Android ui mode is reported as the effective light or dark appearance.",
            ),
            row(Key::TextSize, Choice, &words(text_sizes), "Android font_scale, as Settings > Font size offers it."),
            row(Key::DisplaySize, Choice, &words(display_sizes), &display_note),
            row(
                Key::BoldText,
                Toggle,
                &on_off,
                "Uses Android 12+ font_weight_adjustment; open applications may require relaunch.",
            ),
            row(Key::IncreaseContrast, Toggle, &on_off, "Uses Android high-contrast text."),
            row(
                Key::ReduceMotion,
                Toggle,
                &on_off,
                "Controls window, transition, and animator duration scales together.",
            ),
            row(Key::InvertColors, Toggle, &on_off, "Uses Android color inversion."),
            row(
                Key::ColorFilter,
                Choice,
                &["none", "grayscale", "protanopia", "deuteranopia", "tritanopia"],
                "Uses Android accessibility daltonizer settings.",
            ),
        ]
    }

    pub async fn read(&self, mode: AccessibilitySettingsReadMode) -> TrailResult<AccessibilitySettingsPayload> {
        let keys: Vec<Key> = PLATFORM_KEYS
            .into_iter()
            .filter(|key| mode != AccessibilitySettingsReadMode::Fast || key.is_fast_host_setting())
            .collect();
        // Text and display sizes are probed on every read: their steps are the catalog's.
        let (states, batch) = self.read_observation(&keys, &[Key::TextSize, Key::DisplaySize]).await?;
        AccessibilitySettingsPayload::new(mode, catalog_of(&batch), states)
    }

    pub async fn read_setting(&self, key: Key) -> TrailResult<AccessibilitySettingState> {
        Self::require_platform_key(key)?;
        let (states, _) = self.read_observation(&[key], &[]).await?;
        states.into_iter().next().ok_or_else(|| {
            self.transport_unavailable(READ_OPERATION, "Android accessibility settings returned no state.")
        })
    }

    pub async fn apply(&self, key: Key, value: &str) -> TrailResult<AccessibilitySettingMutationPayload> {
        let previous = self.capture_native_setting(key).await?;
        self.set_and_confirm(key, value, &previous).await
    }

    pub async fn set_and_confirm(
        &self,
        key: Key,
        value: &str,
        previous_snapshot: &AndroidAccessibilityNativeSettingSnapshot,
    ) -> TrailResult<AccessibilitySettingMutationPayload> {
        Self::require_platform_key(key)?;
        if previous_snapshot.key != key {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The Android accessibility native snapshot does not match the setting.",
            )
            .detail("setting", key.as_str()));
        }
        let previous = &previous_snapshot.semantic_state;
        if !previous.supported {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                previous.reason.as_deref().unwrap_or("The Android accessibility setting is unavailable."),
            )
            .detail("setting", key.as_str())
            .detail("serial", self.serial.as_str()));
        }
        AccessibilitySettingsCatalog::validate(key, value, previous_snapshot.descriptor.as_slice())?;
        let command = Self::mutation_command(key, value, previous_snapshot.physical_density)?;
        self.execute_mutation(&command, key).await?;
        let current = self.read_setting(key).await?;
        if !current.supported || current.value.as_deref() != Some(value) {
            return Err(self.uncertain_mutation(key, value, current.value.as_deref().unwrap_or("unsupported")));
        }
        Ok(AccessibilitySettingMutationPayload { previous: previous.clone(), current })
    }

    pub async fn capture_native_setting(&self, key: Key) -> TrailResult<AndroidAccessibilityNativeSettingSnapshot> {
        Self::require_platform_key(key)?;
        let (states, batch) = self.read_observation(&[key], &[]).await?;
        let state = states.into_iter().next();
        match state {
            Some(state) if state.supported => native_snapshot(key, state, &batch),
            state => Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                state
                    .and_then(|state| state.reason)
                    .unwrap_or_else(|| "The Android accessibility native setting is unavailable.".to_owned()),
            )
            .detail("setting", key.as_str())),
        }
    }

    pub async fn restore_native_setting(
        &self,
        snapshot: &AndroidAccessibilityNativeSettingSnapshot,
    ) -> TrailResult<AccessibilitySettingState> {
        let current = self.capture_native_setting(snapshot.key).await?;
        if current == *snapshot {
            return Ok(current.semantic_state);
        }
        self.execute_mutation(&snapshot.ledger_restore().command(), snapshot.key).await?;
        let confirmed = self.capture_native_setting(snapshot.key).await?;
        if confirmed != *snapshot {
            return Err(self.uncertain_mutation(snapshot.key, "native-snapshot", "native-confirmation-mismatch"));
        }
        Ok(confirmed.semantic_state)
    }

    pub fn require_platform_key(key: Key) -> TrailResult<()> {
        if PLATFORM_KEYS.contains(&key) {
            return Ok(());
        }
        Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "Android has no such accessibility setting.")
            .detail("setting", key.as_str()))
    }

    pub fn mutation_command(key: Key, value: &str, physical_density: Option<i64>) -> TrailResult<String> {
        Self::require_platform_key(key)?;
        let invalid =
            |message: &str| Err(TrailError::new(TrailErrorCode::InvalidArgument, message).detail("value", value));
        let bit = if value == "on" { "1" } else { "0" };
        Ok(match key {
            Key::Appearance => format!("cmd uimode night {}", if value == "dark" { "yes" } else { "no" }),
            Key::TextSize => match font_scale(value) {
                Some(scale) => format!("settings put system font_scale {scale}"),
                None => return invalid("The Android text-size projection is unavailable."),
            },
            Key::DisplaySize => match (value.parse::<i64>().ok().filter(|density| *density > 0), physical_density) {
                // Settings clears the override when the default is chosen; so does Trail.
                (Some(density), Some(physical)) if density == physical => "wm density reset".to_owned(),
                (Some(density), Some(_)) => format!("wm density {density}"),
                _ => return invalid("The Android display-size density is unavailable."),
            },
            Key::InvertColors => format!("settings put secure accessibility_display_inversion_enabled {bit}"),
            Key::BoldText => {
                format!("settings put secure font_weight_adjustment {}", if value == "on" { "300" } else { "0" })
            }
            Key::IncreaseContrast => format!("settings put secure high_text_contrast_enabled {bit}"),
            Key::ReduceMotion => {
                let scale = if value == "on" { "0" } else { "1" };
                ["window_animation_scale", "transition_animation_scale", "animator_duration_scale"]
                    .map(|name| format!("settings put global {name} {scale}"))
                    .join(" && ")
            }
            Key::ColorFilter if value == "none" => {
                "settings put secure accessibility_display_daltonizer_enabled 0".to_owned()
            }
            Key::ColorFilter => match COLOR_FILTERS.iter().find(|(name, _)| *name == value) {
                Some((_, code)) => format!(
                    "settings put secure accessibility_display_daltonizer {code} && \
                     settings put secure accessibility_display_daltonizer_enabled 1"
                ),
                None => return invalid("The Android color-filter projection is unavailable."),
            },
            Key::ReduceTransparency | Key::ButtonShapes => {
                return invalid("Android has no such accessibility setting.");
            }
        })
    }

    async fn read_observation(
        &self,
        keys: &[Key],
        catalog_keys: &[Key],
    ) -> TrailResult<(Vec<AccessibilitySettingState>, ParsedBatch)> {
        let probes = PLATFORM_KEYS
            .into_iter()
            .filter(|key| keys.contains(key) || catalog_keys.contains(key))
            .flat_map(|key| read_probes(key).iter().copied());
        let result = self.run(read_script(probes, &self.expected_boot_identity), READ_OPERATION).await?;
        let batch = ParsedBatch::parse(&result.standard_output);
        self.verify_read_fence(&batch, &result)?;
        let states = keys.iter().map(|key| setting_state(*key, &batch)).collect::<TrailResult<_>>()?;
        Ok((states, batch))
    }

    fn verify_read_fence(&self, batch: &ParsedBatch, result: &CommandResult) -> TrailResult<()> {
        let Some(before) = batch.boot_identity(section::BOOT_BEFORE) else {
            return Err(self.transport_unavailable(READ_OPERATION, "The Android boot identity could not be read."));
        };
        if before != self.expected_boot_identity {
            return Err(self.device_changed(&before));
        }
        if !result.termination.succeeded() || !batch.saw_end {
            return Err(self.transport_unavailable(READ_OPERATION, "The Android accessibility settings batch failed."));
        }
        if batch.boot_identity(section::BOOT_AFTER).as_ref() != Some(&self.expected_boot_identity) {
            return Err(self.device_changed(batch.section(section::BOOT_AFTER).unwrap_or("unproven")));
        }
        Ok(())
    }

    async fn execute_mutation(&self, command: &str, key: Key) -> TrailResult<()> {
        let result = self.run(mutation_script(command, &self.expected_boot_identity), MUTATE_OPERATION).await?;
        let batch = ParsedBatch::parse(&result.standard_output);
        let Some(before) = batch.boot_identity(section::BOOT_BEFORE) else {
            return Err(TrailError::new(
                TrailErrorCode::DeviceChanged,
                "The Android boot identity could not be proven before mutation.",
            )
            .retryable(true)
            .detail("setting", key.as_str())
            .detail("serial", self.serial.as_str())
            .detail("expectedBootIdentity", self.expected_boot_identity.as_str()));
        };
        if before != self.expected_boot_identity {
            return Err(self.device_changed(&before));
        }
        if !batch.has_seen(section::MUTATION_BEGIN) {
            return Err(TrailError::new(
                TrailErrorCode::DeviceChanged,
                "The Android mutation did not pass its boot fence.",
            )
            .retryable(true)
            .detail("setting", key.as_str())
            .detail("serial", self.serial.as_str()));
        }
        let status = batch.section(section::MUTATION_STATUS).and_then(|status| status.parse::<i64>().ok());
        let proven = batch.boot_identity(section::BOOT_AFTER).as_ref() == Some(&self.expected_boot_identity)
            && batch.saw_end
            && status == Some(0)
            && result.termination.succeeded();
        if proven {
            return Ok(());
        }
        Err(self.uncertain_mutation(
            key,
            &format!("boot:{}", self.expected_boot_identity),
            batch.section(section::BOOT_AFTER).unwrap_or("unproven"),
        ))
    }

    async fn run(&self, script: String, operation: &str) -> TrailResult<CommandResult> {
        let command = AndroidCommand::new(&self.adb_path, ["-s", self.serial.as_str(), "shell", script.as_str()]);
        self.command_runner.run(command, self.command_timeout).await.map_err(|error| {
            LOG.debug(
                "Android accessibility settings command failed.",
                &[("operation", LogValue::private(operation)), ("cause", LogValue::error(&error))],
            );
            self.transport_unavailable(operation, "The Android accessibility settings command could not be executed.")
        })
    }

    fn transport_unavailable(&self, operation: &str, message: &str) -> TrailError {
        TrailError::new(TrailErrorCode::HostTransportUnavailable, message)
            .retryable(true)
            .detail("operation", operation)
            .detail("serial", self.serial.as_str())
    }

    fn device_changed(&self, actual_boot_identity: &str) -> TrailError {
        TrailError::new(
            TrailErrorCode::DeviceChanged,
            "The Android boot identity changed during accessibility settings.",
        )
        .retryable(true)
        .detail("serial", self.serial.as_str())
        .detail("expectedBootIdentity", self.expected_boot_identity.as_str())
        .detail("actualBootIdentity", actual_boot_identity)
    }

    fn uncertain_mutation(&self, key: Key, expected: &str, actual: &str) -> TrailError {
        TrailError::new(
            TrailErrorCode::ActionOutcomeUnknown,
            "The Android accessibility setting mutation outcome could not be proven.",
        )
        .retryable(true)
        .detail("setting", key.as_str())
        .detail("serial", self.serial.as_str())
        .detail("expected", expected)
        .detail("actual", actual)
    }
}

fn catalog_of(batch: &ParsedBatch) -> Vec<AccessibilitySettingDescriptor> {
    let current_text_size = batch.section(section::TEXT_SIZE).and_then(text_size);
    AndroidAccessibilitySettingsController::catalog(
        &text_sizes(current_text_size.as_deref()),
        &offered_display_sizes(batch).unwrap_or_default(),
        parse_display_density(batch.section(section::DISPLAY_DENSITY)).map(|density| density.physical),
    )
}

fn offered_display_sizes(batch: &ParsedBatch) -> Option<Vec<String>> {
    display_sizes(
        parse_display_density(batch.section(section::DISPLAY_DENSITY)),
        parse_physical_minimum_dimension(batch.section(section::DISPLAY_SIZE)),
    )
}

fn snapshot_unavailable(key: Key, native_setting: &str) -> TrailError {
    TrailError::new(
        TrailErrorCode::CapabilityUnavailable,
        "The exact Android accessibility setting cannot be captured for restoration.",
    )
    .detail("setting", key.as_str())
    .detail("nativeSetting", native_setting)
}

fn required_section<'a>(name: &str, key: Key, batch: &'a ParsedBatch) -> TrailResult<&'a str> {
    if batch.has_seen(name) {
        Ok(batch.section(name).unwrap_or_default())
    } else {
        Err(snapshot_unavailable(key, name))
    }
}

/// A numeric setting exactly as the device wrote it; `None` when it is not set.
fn numeric_native_value(raw: &str, key: Key, native_setting: &str) -> TrailResult<Option<String>> {
    let value = raw.trim();
    if value.is_empty() || value == "null" {
        return Ok(None);
    }
    if value.len() > 64 || !value.parse::<f64>().is_ok_and(f64::is_finite) {
        return Err(snapshot_unavailable(key, native_setting));
    }
    Ok(Some(value.to_owned()))
}

fn native_night_mode(output: &str) -> Option<String> {
    let output = output.to_lowercase();
    output
        .split('\n')
        .filter_map(|line| line.split_once(':'))
        .filter(|(label, _)| label.trim() == "night mode")
        .map(|(_, mode)| mode.trim())
        .find(|mode| matches!(*mode, "yes" | "no" | "auto"))
        .map(str::to_owned)
}

fn native_snapshot(
    key: Key,
    semantic_state: AccessibilitySettingState,
    batch: &ParsedBatch,
) -> TrailResult<AndroidAccessibilityNativeSettingSnapshot> {
    let setting = |namespace: &str, section_name: &str, name: &str| -> TrailResult<AndroidSettingRestoreOperation> {
        let value = numeric_native_value(required_section(section_name, key, batch)?, key, name)?;
        Ok(AndroidSettingRestoreOperation::Setting { namespace: namespace.to_owned(), name: name.to_owned(), value })
    };
    let restore_operations: Vec<AndroidSettingRestoreOperation> = match key {
        Key::Appearance => {
            let mode = native_night_mode(required_section(section::APPEARANCE, key, batch)?)
                .ok_or_else(|| snapshot_unavailable(key, "cmd uimode night"))?;
            vec![AndroidSettingRestoreOperation::UiModeNight { mode }]
        }
        Key::TextSize => vec![setting("system", section::TEXT_SIZE, "font_scale")?],
        Key::DisplaySize => {
            let density = parse_display_density(Some(required_section(section::DISPLAY_DENSITY, key, batch)?))
                .ok_or_else(|| snapshot_unavailable(key, "wm density"))?;
            vec![AndroidSettingRestoreOperation::WmDensity { density: density.override_density }]
        }
        Key::InvertColors => {
            vec![setting("secure", section::INVERT_COLORS, "accessibility_display_inversion_enabled")?]
        }
        Key::BoldText => vec![setting("secure", section::BOLD_TEXT, "font_weight_adjustment")?],
        Key::IncreaseContrast => {
            vec![setting("secure", section::INCREASE_CONTRAST, "high_text_contrast_enabled")?]
        }
        Key::ReduceMotion => vec![
            setting("global", section::WINDOW_ANIMATION, "window_animation_scale")?,
            setting("global", section::TRANSITION_ANIMATION, "transition_animation_scale")?,
            setting("global", section::ANIMATOR_DURATION, "animator_duration_scale")?,
        ],
        Key::ColorFilter => vec![
            setting("secure", section::DALTONIZER, "accessibility_display_daltonizer")?,
            setting("secure", section::DALTONIZER_ENABLED, "accessibility_display_daltonizer_enabled")?,
        ],
        Key::ReduceTransparency | Key::ButtonShapes => return Err(snapshot_unavailable(key, key.as_str())),
    };
    Ok(AndroidAccessibilityNativeSettingSnapshot {
        key,
        semantic_state,
        restore_operations,
        descriptor: catalog_of(batch).into_iter().find(|descriptor| descriptor.key == key),
        physical_density: parse_display_density(batch.section(section::DISPLAY_DENSITY))
            .map(|density| density.physical),
    })
}

fn is_null(value: Option<&str>) -> bool {
    value.is_none_or(|value| matches!(value.trim(), "" | "null"))
}

fn number(value: Option<&str>) -> Option<f64> {
    if is_null(value) { None } else { value?.trim().parse().ok() }
}

fn setting_state(key: Key, batch: &ParsedBatch) -> TrailResult<AccessibilitySettingState> {
    let on_off = |on: bool| Ok((if on { "on" } else { "off" }).to_owned());
    // The value, or the native setting that could not be read.
    let value: Result<String, &str> = match key {
        Key::Appearance => {
            effective_appearance(batch.section(section::APPEARANCE)).map(str::to_owned).ok_or("cmd uimode night")
        }
        Key::TextSize => text_size(batch.section(section::TEXT_SIZE).unwrap_or("null")).ok_or("font_scale"),
        // Only a density the catalog can offer is reported, so the value is always a step.
        Key::DisplaySize => parse_display_density(batch.section(section::DISPLAY_DENSITY))
            .filter(|_| offered_display_sizes(batch).is_some())
            .map(|density| density.effective().to_string())
            .ok_or("wm density"),
        Key::InvertColors => {
            let raw = batch.section(section::INVERT_COLORS);
            if is_null(raw) {
                on_off(false)
            } else {
                number(raw).ok_or("accessibility_display_inversion_enabled").and_then(|enabled| on_off(enabled == 1.0))
            }
        }
        Key::BoldText => {
            let raw = batch.section(section::BOLD_TEXT);
            if is_null(raw) && number(batch.section(section::SDK_LEVEL)).is_some_and(|sdk| sdk >= 31.0) {
                on_off(false)
            } else {
                number(raw).ok_or("font_weight_adjustment").and_then(|adjustment| on_off(adjustment > 0.0))
            }
        }
        Key::IncreaseContrast => on_off(batch.section(section::INCREASE_CONTRAST) == Some("1")),
        Key::ReduceMotion => {
            // An unset scale is the Android default, 1.0 (a fresh AVD often has only some set).
            [section::WINDOW_ANIMATION, section::TRANSITION_ANIMATION, section::ANIMATOR_DURATION]
                .into_iter()
                .map(|name| {
                    let raw = batch.section(name);
                    if is_null(raw) { Some(1.0) } else { number(raw) }
                })
                .collect::<Option<Vec<f64>>>()
                .ok_or("animation_scales")
                .and_then(|scales| on_off(scales.iter().all(|scale| *scale == 0.0)))
        }
        Key::ColorFilter if batch.section(section::DALTONIZER_ENABLED) != Some("1") => Ok("none".to_owned()),
        Key::ColorFilter => COLOR_FILTERS
            .iter()
            .find(|(_, code)| batch.section(section::DALTONIZER) == Some(*code))
            .map(|(name, _)| (*name).to_owned())
            .ok_or("display_daltonizer"),
        Key::ReduceTransparency | Key::ButtonShapes => Err(key.as_str()),
    };
    match value {
        Ok(value) => AccessibilitySettingState::new(key, Some(value), true, None),
        Err(native_setting) => AccessibilitySettingState::new(
            key,
            None,
            false,
            Some(format!("Android setting {native_setting} returned an unreadable value.")),
        ),
    }
}

fn effective_appearance(output: Option<&str>) -> Option<&'static str> {
    let output = output?.to_lowercase();
    let has_word = |line: &str, word: &str| {
        line.split(|c: char| !(c.is_alphanumeric() || c == '_')).any(|candidate| candidate == word)
    };
    output
        .split('\n')
        .filter(|line| line.contains("computed") || line.contains("effective") || !line.contains("auto"))
        .rev()
        .find_map(|line| {
            if has_word(line, "yes") {
                Some("dark")
            } else if has_word(line, "no") {
                Some("light")
            } else {
                None
            }
        })
}
