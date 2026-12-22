//! The accessibility settings over adb: the shell batches, the boot fence, the native snapshots
//! and the steps Android Settings offers.

use std::collections::{HashSet, VecDeque};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use trail_android::AndroidRunningInstance;
use trail_android::command::{
    AndroidCommand, CommandError, CommandErrorKind, CommandResult, CommandRunner, CommandTermination,
};
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode};
use trail_tools::{
    AccessibilitySettingKey as Key, AccessibilitySettingsPayload, AccessibilitySettingsReadMode,
};

use super::support::{AVD, SERIAL};
use crate::{
    AndroidAccessibilitySettingsController, AndroidAccessibilitySettingsRestoreStore,
    AndroidAccessibilitySettingsScope, AndroidDisplayDensity, PLATFORM_KEYS, display_density_steps, display_sizes,
    parse_display_density, parse_physical_minimum_dimension, text_size,
};

const BOOT_IDENTITY: &str = "11111111-2222-3333-4444-555555555555";
const OTHER_BOOT_IDENTITY: &str = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee";
const MARKER: &str = "__TRAIL_AX_SETTINGS_V1__:";

/// An adb that answers each command with the next queued result and refuses one too many.
#[derive(Default)]
struct QueueAdb {
    results: Mutex<VecDeque<CommandResult>>,
    commands: Mutex<Vec<AndroidCommand>>,
}

impl QueueAdb {
    fn new(results: impl IntoIterator<Item = CommandResult>) -> Arc<Self> {
        Arc::new(Self { results: Mutex::new(results.into_iter().collect()), commands: Mutex::default() })
    }

    fn commands(&self) -> Vec<AndroidCommand> {
        self.commands.lock().unwrap().clone()
    }

    fn scripts(&self) -> Vec<String> {
        self.commands().into_iter().map(|command| command.arguments[3].clone()).collect()
    }
}

impl CommandRunner for QueueAdb {
    async fn run(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        self.commands.lock().unwrap().push(command.clone());
        self.results
            .lock()
            .unwrap()
            .pop_front()
            .ok_or_else(|| CommandError::new(CommandErrorKind::SubprocessFailed, &command, None))
    }
}

fn exited(code: i32, standard_output: String) -> CommandResult {
    CommandResult { termination: CommandTermination::Exited(code), standard_output, standard_error: String::new() }
}

fn ok(standard_output: String) -> CommandResult {
    exited(0, standard_output)
}

fn sections(sections: &[(&str, &str)]) -> String {
    sections.iter().map(|(section, value)| format!("{MARKER}{section}\n{value}\n")).collect()
}

fn batch(values: &[(&str, &str)]) -> String {
    format!("{}{MARKER}end\n", sections(values))
}

/// A read batch between the two boot proofs.
fn read_batch(values: &[(&str, &str)]) -> CommandResult {
    let mut all = vec![("boot.before", BOOT_IDENTITY)];
    all.extend_from_slice(values);
    all.push(("boot.after", BOOT_IDENTITY));
    ok(batch(&all))
}

fn appearance(value: &str) -> CommandResult {
    read_batch(&[("appearance", value)])
}

fn setting(section: &str, value: &str) -> CommandResult {
    read_batch(&[(section, value)])
}

fn animations(window: &str, transition: &str, animator: &str) -> CommandResult {
    read_batch(&[
        ("window-animation-scale", window),
        ("transition-animation-scale", transition),
        ("animator-duration-scale", animator),
    ])
}

fn display(density: &str) -> CommandResult {
    read_batch(&[("display-density", density), ("display-physical-size", "Physical size: 1080x2400")])
}

fn mutated(post_boot_identity: &str) -> CommandResult {
    ok(batch(&[
        ("boot.before", BOOT_IDENTITY),
        ("mutation.begin", ""),
        ("mutation.status", "0"),
        ("boot.after", post_boot_identity),
    ]))
}

fn controller(adb: &Arc<QueueAdb>) -> AndroidAccessibilitySettingsController {
    let device_id = DeviceId::new(DeviceNamespace::AndroidEmulator, AVD).unwrap();
    AndroidAccessibilitySettingsController::new(
        "/sdk/platform-tools/adb",
        adb.clone(),
        Duration::from_secs(5),
        &AndroidRunningInstance::new(device_id, SERIAL, BOOT_IDENTITY),
    )
}

fn accepted(payload: &AccessibilitySettingsPayload, key: Key) -> Vec<&str> {
    let descriptor = payload.catalog.iter().find(|descriptor| descriptor.key == key).unwrap();
    descriptor.accepted_values.iter().map(String::as_str).collect()
}

fn keys(payload: &AccessibilitySettingsPayload) -> Vec<Key> {
    payload.settings.iter().map(|state| state.key).collect()
}

fn values(payload: &AccessibilitySettingsPayload) -> Vec<Option<&str>> {
    payload.settings.iter().map(|state| state.value.as_deref()).collect()
}

#[tokio::test]
async fn a_full_read_batches_the_settings_and_omits_the_ios_only_keys() {
    let output = format!(
        "adb preamble that is not a section\n{}",
        batch(&[
            ("boot.before", BOOT_IDENTITY),
            ("appearance", "Night mode: auto\nNight mode last computed: yes"),
            ("text-size", "1.15000004"),
            ("bold-text", "300"),
            ("display-density", "Physical density: 420\nOverride density: 460"),
            ("display-physical-size", "Physical size: 1080x2400"),
            ("increase-contrast", "1"),
            ("window-animation-scale", "0.0"),
            ("transition-animation-scale", "0"),
            ("animator-duration-scale", "0.00"),
            ("invert-colors", "1"),
            ("daltonizer-enabled", "1"),
            ("daltonizer", "12"),
            ("boot.after", BOOT_IDENTITY),
        ])
    );
    let adb = QueueAdb::new([ok(output)]);

    let payload = controller(&adb).read(AccessibilitySettingsReadMode::Full).await.unwrap();

    assert_eq!(payload.mode, AccessibilitySettingsReadMode::Full);
    let catalog_keys: Vec<Key> = payload.catalog.iter().map(|descriptor| descriptor.key).collect();
    assert_eq!(catalog_keys, PLATFORM_KEYS);
    assert_eq!(keys(&payload), PLATFORM_KEYS);
    assert_eq!(accepted(&payload, Key::TextSize), ["0.85x", "1x", "1.15x", "1.3x", "1.5x", "1.8x", "2x"]);
    assert_eq!(accepted(&payload, Key::DisplaySize), ["356", "420", "460", "500", "540"]);
    let value = |key| payload.settings.iter().find(|state| state.key == key).and_then(|state| state.value.as_deref());
    assert_eq!(value(Key::Appearance), Some("dark"));
    assert_eq!(value(Key::TextSize), Some("1.15x"));
    assert_eq!(value(Key::DisplaySize), Some("460"));
    assert_eq!(value(Key::InvertColors), Some("on"));
    assert_eq!(value(Key::BoldText), Some("on"));
    assert_eq!(value(Key::IncreaseContrast), Some("on"));
    assert_eq!(value(Key::ReduceMotion), Some("on"));
    assert_eq!(value(Key::ColorFilter), Some("deuteranopia"));

    let commands = adb.commands();
    assert_eq!(commands.len(), 1);
    assert_eq!(commands[0].executable, std::path::PathBuf::from("/sdk/platform-tools/adb"));
    assert_eq!(commands[0].arguments.len(), 4);
    assert_eq!(commands[0].arguments[..3], ["-s", SERIAL, "shell"]);
    let script = &commands[0].arguments[3];
    for part in [
        "cmd uimode night",
        "settings get global window_animation_scale",
        "wm density",
        "wm size",
        "accessibility_display_inversion_enabled",
        "/proc/sys/kernel/random/boot_id",
        BOOT_IDENTITY,
    ] {
        assert!(script.contains(part), "{part}");
    }
}

#[tokio::test]
async fn a_fast_read_probes_only_the_fast_keys_and_reads_the_effective_appearance() {
    let adb = QueueAdb::new([read_batch(&[
        ("appearance", "Night mode: auto\nNight mode last computed: no"),
        ("text-size", "1.6"),
        ("display-density", "Physical density: 420"),
        ("display-physical-size", "Physical size: 1080x2400"),
        ("increase-contrast", "0"),
    ])]);

    let payload = controller(&adb).read(AccessibilitySettingsReadMode::Fast).await.unwrap();

    assert_eq!(keys(&payload), [Key::Appearance, Key::TextSize, Key::IncreaseContrast]);
    assert_eq!(values(&payload), [Some("light"), Some("1.6x"), Some("off")]);
    // A ratio between steps is the current value, kept in order among the steps.
    assert_eq!(accepted(&payload, Key::TextSize), ["0.85x", "1x", "1.15x", "1.3x", "1.5x", "1.6x", "1.8x", "2x"]);
    assert_eq!(accepted(&payload, Key::DisplaySize), ["356", "420", "460", "500", "540"]);
    let script = &adb.scripts()[0];
    assert!(script.contains("font_scale"));
    assert!(script.contains("high_text_contrast_enabled"));
    assert!(!script.contains("font_weight_adjustment"));
    assert!(!script.contains("animator_duration_scale"));
}

#[tokio::test]
async fn a_fresh_avds_null_font_scale_is_the_android_default() {
    let adb = QueueAdb::new([setting("text-size", "null")]);

    let state = controller(&adb).read_setting(Key::TextSize).await.unwrap();

    assert!(state.supported);
    assert_eq!(state.value.as_deref(), Some("1x"));
}

#[tokio::test]
async fn an_unset_bold_text_on_android_12_reads_off() {
    let adb = QueueAdb::new([read_batch(&[("bold-text", "null"), ("sdk-level", "36")])]);

    let state = controller(&adb).read_setting(Key::BoldText).await.unwrap();

    assert!(state.supported);
    assert_eq!(state.value.as_deref(), Some("off"));
}

#[tokio::test]
async fn before_android_12_a_missing_setting_does_not_claim_bold_text() {
    let adb = QueueAdb::new([read_batch(&[("bold-text", "null"), ("sdk-level", "30")])]);

    let state = controller(&adb).read_setting(Key::BoldText).await.unwrap();

    assert!(!state.supported);
    assert_eq!(state.value, None);
    assert!(state.reason.unwrap().contains("font_weight_adjustment"));
}

#[tokio::test]
async fn an_unavailable_bold_text_refuses_the_change_after_the_probe() {
    let adb = QueueAdb::new([setting("bold-text", "null")]);

    let error = controller(&adb).apply(Key::BoldText, "on").await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(adb.commands().len(), 1);
}

#[tokio::test]
async fn unset_animation_scales_are_the_default_and_a_partly_unreadable_set_is_unsupported() {
    let mixed = QueueAdb::new([animations("1.0", "1.0", "null")]);
    let mixed = controller(&mixed).read_setting(Key::ReduceMotion).await.unwrap();
    assert!(mixed.supported);
    assert_eq!(mixed.value.as_deref(), Some("off"));

    let unset = QueueAdb::new([animations("null", "null", "null")]);
    let unset = controller(&unset).read_setting(Key::ReduceMotion).await.unwrap();
    assert!(unset.supported);
    assert_eq!(unset.value.as_deref(), Some("off"));

    let partial = QueueAdb::new([animations("1", "malformed", "1")]);
    let partial = controller(&partial).read_setting(Key::ReduceMotion).await.unwrap();
    assert!(!partial.supported);
    assert!(partial.reason.unwrap().contains("animation_scales"));
}

#[test]
fn font_scales_are_reported_raw_snapping_only_float_noise_onto_a_step() {
    for (raw, expected) in [
        ("0.85", "0.85x"),
        ("1.0", "1x"),
        ("1.15000004", "1.15x"),
        ("1.30", "1.3x"),
        ("1.6", "1.6x"),
        ("1.075", "1.075x"),
        ("2.0", "2x"),
        ("null", "1x"),
    ] {
        assert_eq!(text_size(raw).as_deref(), Some(expected), "{raw}");
    }
}

#[test]
fn each_supported_setting_maps_to_its_android_command() {
    for (key, value, command) in [
        (Key::Appearance, "dark", "cmd uimode night yes"),
        (Key::TextSize, "2x", "settings put system font_scale 2"),
        (Key::TextSize, "1.15x", "settings put system font_scale 1.15"),
        (Key::DisplaySize, "460", "wm density 460"),
        (Key::DisplaySize, "420", "wm density reset"),
        (Key::InvertColors, "on", "settings put secure accessibility_display_inversion_enabled 1"),
        (Key::BoldText, "on", "settings put secure font_weight_adjustment 300"),
        (Key::IncreaseContrast, "off", "settings put secure high_text_contrast_enabled 0"),
        (
            Key::ReduceMotion,
            "on",
            "settings put global window_animation_scale 0 && settings put global transition_animation_scale 0 \
             && settings put global animator_duration_scale 0",
        ),
        (
            Key::ColorFilter,
            "tritanopia",
            "settings put secure accessibility_display_daltonizer 13 && settings put secure \
             accessibility_display_daltonizer_enabled 1",
        ),
        (Key::ColorFilter, "none", "settings put secure accessibility_display_daltonizer_enabled 0"),
    ] {
        assert_eq!(
            AndroidAccessibilitySettingsController::mutation_command(key, value, Some(420)).unwrap(),
            command,
            "{}={value}",
            key.as_str()
        );
    }
}

#[tokio::test]
async fn a_change_is_fenced_and_confirmed() {
    let adb = QueueAdb::new([appearance("Night mode: no"), mutated(BOOT_IDENTITY), appearance("Night mode: yes")]);
    let controller = controller(&adb);
    let previous = controller.capture_native_setting(Key::Appearance).await;
    let previous = previous.unwrap();

    let mutation = controller.set_and_confirm(Key::Appearance, "dark", &previous).await.unwrap();

    assert_eq!(mutation.previous.value.as_deref(), Some("light"));
    assert_eq!(mutation.current.value.as_deref(), Some("dark"));
    let scripts = adb.scripts();
    assert_eq!(scripts.len(), 3);
    for part in ["cmd uimode night yes", "mutation.begin", "mutation.status", "boot.before", "boot.after"] {
        assert!(scripts[1].contains(part), "{part}");
    }
}

/// Captures, changes and restores one setting; returns the three states and every script run.
async fn change_and_restore(
    key: Key,
    value: &str,
    before: CommandResult,
    after: CommandResult,
) -> (Option<String>, Option<String>, Option<String>, Vec<String>) {
    let adb = QueueAdb::new([
        before.clone(),
        mutated(BOOT_IDENTITY),
        after.clone(),
        after,
        mutated(BOOT_IDENTITY),
        before,
    ]);
    let controller = controller(&adb);
    let snapshot = controller.capture_native_setting(key).await.unwrap();
    let mutation = controller.set_and_confirm(key, value, &snapshot).await.unwrap();
    let restored = controller.restore_native_setting(&snapshot).await.unwrap();
    (mutation.previous.value, mutation.current.value, restored.value, adb.scripts())
}

fn some(value: &str) -> Option<String> {
    Some(value.to_owned())
}

#[tokio::test]
async fn restoring_puts_an_unset_font_scale_back_unset() {
    let (previous, current, restored, scripts) = change_and_restore(
        Key::TextSize,
        "1.15x",
        setting("text-size", "null"),
        setting("text-size", "1.15"),
    )
    .await;

    assert_eq!(previous, some("1x"));
    assert_eq!(current, some("1.15x"));
    assert_eq!(restored, some("1x"));
    assert!(scripts[1].contains("settings put system font_scale 1.15"));
    assert!(scripts[4].contains("settings delete system font_scale"));
}

#[tokio::test]
async fn restoring_puts_the_automatic_appearance_back() {
    let (_, _, restored, scripts) = change_and_restore(
        Key::Appearance,
        "dark",
        appearance("Night mode: auto\nNight mode last computed: no"),
        appearance("Night mode: yes"),
    )
    .await;

    assert_eq!(restored, some("light"));
    assert!(scripts[4].contains("cmd uimode night auto"));
}

#[tokio::test]
async fn restoring_puts_custom_animation_scales_back() {
    let (_, _, restored, scripts) = change_and_restore(
        Key::ReduceMotion,
        "on",
        animations("0.25", "0.75", "1.5"),
        animations("0", "0", "0"),
    )
    .await;

    assert_eq!(restored, some("off"));
    // The native values are quoted once for the inner restore command, then that complete command
    // is quoted again as the argument to `sh -c` by the fenced mutation script.
    assert!(scripts[4].contains(r"window_animation_scale '\''0.25'\''"));
    assert!(scripts[4].contains(r"transition_animation_scale '\''0.75'\''"));
    assert!(scripts[4].contains(r"animator_duration_scale '\''1.5'\''"));
}

#[tokio::test]
async fn the_restore_store_keeps_the_first_native_snapshot() {
    let adb = QueueAdb::new([
        appearance("Night mode: auto\nNight mode last computed: no"),
        appearance("Night mode: yes"),
    ]);
    let controller = controller(&adb);
    let original = controller.capture_native_setting(Key::Appearance).await.unwrap();
    let later = controller.capture_native_setting(Key::Appearance).await.unwrap();
    let store = AndroidAccessibilitySettingsRestoreStore::default();
    let scope = AndroidAccessibilitySettingsScope {
        device_id: DeviceId::new(DeviceNamespace::AndroidEmulator, "Pixel_API_36").unwrap(),
        session_id: "session-accessibility-restore".to_owned(),
        generation: 7,
    };

    store.preserve_if_absent(&original, &scope);
    store.preserve_if_absent(&later, &scope);

    assert_eq!(store.snapshot(Key::Appearance, &scope), Some(original));
    store.remove(&HashSet::from([Key::Appearance]), &scope);
    assert_eq!(store.snapshot(Key::Appearance, &scope), None);
}

#[tokio::test]
async fn android_has_no_ios_only_setting_and_runs_nothing_for_it() {
    for key in [Key::ReduceTransparency, Key::ButtonShapes] {
        let adb = QueueAdb::new([]);

        let error: TrailError = controller(&adb).apply(key, "on").await.unwrap_err();

        assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
        assert_eq!(error.detail_value("setting"), Some(key.as_str()));
        assert!(adb.commands().is_empty());
    }
}

#[tokio::test]
async fn a_boot_mismatch_before_a_read_is_a_changed_device() {
    let adb = QueueAdb::new([exited(91, sections(&[("boot.before", OTHER_BOOT_IDENTITY)]))]);

    let error = controller(&adb).read(AccessibilitySettingsReadMode::Fast).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::DeviceChanged);
    assert!(error.retryable);
}

#[tokio::test]
async fn a_boot_mismatch_after_a_change_is_an_unknown_outcome_and_skips_the_confirmation() {
    let adb = QueueAdb::new([appearance("Night mode: no"), mutated(OTHER_BOOT_IDENTITY)]);

    let error = controller(&adb).apply(Key::Appearance, "dark").await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::ActionOutcomeUnknown);
    assert!(error.retryable);
    assert_eq!(adb.commands().len(), 2);
}

#[tokio::test]
async fn a_change_that_does_not_confirm_is_an_unknown_outcome() {
    let adb = QueueAdb::new([appearance("Night mode: no"), mutated(BOOT_IDENTITY), appearance("Night mode: no")]);

    let error = controller(&adb).apply(Key::Appearance, "dark").await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::ActionOutcomeUnknown);
}

#[test]
fn display_size_steps_follow_android_settings() {
    for (density, minimum, steps) in [
        (420, 1080, vec![356, 420, 460, 500, 540]),
        (440, 1080, vec![374, 440, 490, 540]),
        (320, 720, vec![272, 320, 360]),
        (160, 1600, vec![136, 160, 186, 212, 240]),
    ] {
        assert_eq!(display_density_steps(density, minimum), steps, "{density}dpi min {minimum}px");
    }
}

#[test]
fn wm_density_and_size_give_the_physical_override_and_smaller_side() {
    assert_eq!(
        parse_display_density(Some("Physical density: 420")),
        Some(AndroidDisplayDensity { physical: 420, override_density: None })
    );
    let overridden = parse_display_density(Some("Physical density: 420\nOverride density: 333"));
    assert_eq!(overridden.map(|density| density.effective()), Some(333));
    assert_eq!(parse_display_density(Some("garbage")), None);
    assert_eq!(
        parse_physical_minimum_dimension(Some("Physical size: 1080x2400\nOverride size: 720x1600")),
        Some(1080)
    );
    // A custom override between steps is the current value, kept in order.
    let sizes = display_sizes(overridden, Some(1080)).unwrap();
    assert_eq!(sizes, ["333", "356", "420", "460", "500", "540"]);
}

#[tokio::test]
async fn an_unreadable_display_density_is_unsupported_with_no_steps() {
    let adb = QueueAdb::new([display("error")]);

    let state = controller(&adb).read_setting(Key::DisplaySize).await.unwrap();

    assert!(!state.supported);
    assert!(state.reason.unwrap().contains("wm density"));
}

#[tokio::test]
async fn a_display_size_writes_the_override_and_restoring_resets_it() {
    let (previous, current, restored, scripts) = change_and_restore(
        Key::DisplaySize,
        "500",
        display("Physical density: 420"),
        display("Physical density: 420\nOverride density: 500"),
    )
    .await;

    assert_eq!(previous, some("420"));
    assert_eq!(current, some("500"));
    assert_eq!(restored, some("420"));
    assert!(scripts[1].contains("wm density 500"));
    assert!(scripts[4].contains("wm density reset"));
}

#[tokio::test]
async fn a_value_outside_the_devices_steps_is_refused_before_any_change() {
    let adb = QueueAdb::new([display("Physical density: 420")]);

    let error = controller(&adb).apply(Key::DisplaySize, "480").await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    assert_eq!(adb.commands().len(), 1);
}

#[tokio::test]
async fn an_unset_color_inversion_is_off_and_restoring_unsets_it() {
    let (previous, current, restored, scripts) = change_and_restore(
        Key::InvertColors,
        "on",
        setting("invert-colors", "null"),
        setting("invert-colors", "1"),
    )
    .await;

    assert_eq!(previous, some("off"));
    assert_eq!(current, some("on"));
    assert_eq!(restored, some("off"));
    assert!(scripts[4].contains("settings delete secure accessibility_display_inversion_enabled"));
}
