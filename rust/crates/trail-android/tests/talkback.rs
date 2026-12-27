//! The TalkBack builds Trail knows, what the guest reports, the settings and the keymap.

use trail_android::{
    AndroidSpeechRateSetting, AndroidTalkBackKeymap, AndroidTalkBackObservation, AndroidTalkBackSettings,
    AndroidTalkBackShortcut, AndroidTalkBackSpeechVolume, AndroidTalkBackVariant, uhid_keyboard,
};
use trail_runtime::{ScreenReaderKind, ScreenReaderState, ScreenReaderVariant};

const GOOGLE: &str = AndroidTalkBackVariant::GOOGLE.service_component;
const SAMSUNG: &str = AndroidTalkBackVariant::SAMSUNG.service_component;

fn state(enabled: bool, variant: ScreenReaderVariant, installed: &[ScreenReaderVariant]) -> ScreenReaderState {
    let mut state = ScreenReaderState::new(enabled, ScreenReaderKind::TalkBack);
    state.variant = Some(variant);
    state.installed_variants = Some(installed.to_vec());
    state
}

fn settings(services: Option<&str>, enabled: &str, engine: Option<&str>) -> AndroidTalkBackSettings {
    AndroidTalkBackSettings::new(services.map(str::to_owned), Some(enabled.to_owned()), engine.map(str::to_owned))
}

#[test]
fn samsungs_talkback_on_with_only_samsungs_installed() {
    let observation = AndroidTalkBackObservation::from_shell_output(&format!(
        "com.example/.Other:{SAMSUNG}\n1\n1\ninstalled:com.samsung.android.accessibility.talkback\n"
    ));

    assert_eq!(observation.enabled_variant, Some(AndroidTalkBackVariant::SAMSUNG));
    assert_eq!(observation.installed_variants, [AndroidTalkBackVariant::SAMSUNG]);
    assert!(observation.explores_touch);
    assert_eq!(observation.state(), Some(state(true, ScreenReaderVariant::Samsung, &[ScreenReaderVariant::Samsung])));
}

#[test]
fn off_with_both_installed_turning_on_would_use_samsungs_own() {
    let observation = AndroidTalkBackObservation::from_shell_output(
        "null\n0\n0\ninstalled:com.samsung.android.accessibility.talkback\n\
         installed:com.google.android.marvin.talkback",
    );

    assert!(!observation.enabled());
    assert_eq!(observation.preferred_variant(), Some(AndroidTalkBackVariant::SAMSUNG));
    assert_eq!(
        observation.state(),
        Some(state(false, ScreenReaderVariant::Samsung, &[ScreenReaderVariant::Samsung, ScreenReaderVariant::Google]))
    );
}

#[test]
fn googles_talkback_on_wins_over_the_devices_own_build() {
    let observation = AndroidTalkBackObservation::from_shell_output(&format!(
        "{GOOGLE}\n1\n1\ninstalled:com.google.android.marvin.talkback\n\
         installed:com.samsung.android.accessibility.talkback"
    ));

    assert_eq!(observation.enabled_variant, Some(AndroidTalkBackVariant::GOOGLE));
    let state = observation.state().unwrap();
    assert_eq!(state.variant, Some(ScreenReaderVariant::Google));
    assert_eq!(state.installed_variants, Some(vec![ScreenReaderVariant::Samsung, ScreenReaderVariant::Google]));
}

#[test]
fn no_talkback_at_all_is_a_plain_answer_with_no_state() {
    let observation = AndroidTalkBackObservation::from_shell_output("null\n0\n0\n");

    assert!(!observation.installed());
    assert_eq!(observation.state(), None);
}

#[test]
fn a_service_with_accessibility_off_is_not_on_and_the_short_component_form_counts() {
    let off = AndroidTalkBackObservation::from_shell_output(&format!(
        "{GOOGLE}\n0\n0\ninstalled:com.google.android.marvin.talkback\n"
    ));
    assert_eq!(off.enabled_variant, None);
    let short = AndroidTalkBackObservation::from_shell_output(
        "com.google.android.marvin.talkback/.TalkBackService\n1\n1\ninstalled:com.google.android.marvin.talkback\n",
    );
    assert_eq!(short.enabled_variant, Some(AndroidTalkBackVariant::GOOGLE));
}

#[test]
fn the_state_script_always_succeeds_and_asks_for_every_known_package() {
    let script = AndroidTalkBackObservation::shell_script();

    assert!(script.ends_with("done; true"));
    for variant in AndroidTalkBackVariant::KNOWN {
        assert!(script.contains(variant.package_name));
    }
}

#[test]
fn turning_on_adds_the_chosen_build_and_drops_any_other_talkback() {
    let services = format!("com.example/.Other:{GOOGLE}");
    let enabled =
        settings(Some(&services), "1", Some("com.samsung.SMT")).enabling_talkback(AndroidTalkBackVariant::SAMSUNG);

    assert_eq!(enabled.enabled_accessibility_services, Some(format!("com.example/.Other:{SAMSUNG}")));
    assert_eq!(enabled.accessibility_enabled.as_deref(), Some("1"));
    assert_eq!(enabled.default_speech_engine.as_deref(), Some(AndroidTalkBackSettings::TRAIL_SPEECH_ENGINE));
}

#[test]
fn turning_off_removes_every_talkback_build() {
    let services = format!("{SAMSUNG}:com.example/.Other");
    let others = settings(Some(&services), "1", None).disabling_talkback();
    assert_eq!(others.enabled_accessibility_services.as_deref(), Some("com.example/.Other"));

    let only = settings(Some(SAMSUNG), "1", None).disabling_talkback();
    assert_eq!(only.enabled_accessibility_services, None);
    assert_eq!(only.accessibility_enabled.as_deref(), Some("0"));
}

#[test]
fn the_keymap_follows_the_installed_version_and_unknown_stays_default() {
    use AndroidTalkBackKeymap::{Enhanced, Standard};
    for (version, keymap) in [
        (Some("16.0.0.123"), Standard),
        (Some("16.1.9"), Standard),
        (Some("15.1.01.1"), Standard),
        (Some("16.2.00.13"), Enhanced),
        (Some("17.1.0.1003738110"), Enhanced),
        (None, Standard),
        (Some("beta"), Standard),
    ] {
        assert_eq!(AndroidTalkBackKeymap::new(version), keymap, "{version:?}");
    }
}

#[test]
fn the_version_is_read_from_dumpsys_line() {
    assert_eq!(
        AndroidTalkBackKeymap::version_name("    versionName=17.1.0.1003738110\n").as_deref(),
        Some("17.1.0.1003738110")
    );
    assert_eq!(AndroidTalkBackKeymap::version_name(""), None);
}

#[test]
fn enhanced_clicks_with_search_space() {
    assert_eq!(AndroidTalkBackShortcut::ENHANCED_ACTIVATE.modifiers, ["Meta"]);
    assert_eq!(AndroidTalkBackShortcut::ENHANCED_ACTIVATE.key, " ");
}

#[test]
fn with_no_service_enabled_the_runners_flag_is_recorded_as_off() {
    let read = settings(None, "1", Some("com.google.android.tts"));

    assert_eq!(read.without_trail_client_flag().accessibility_enabled.as_deref(), Some("0"));
    assert_eq!(read.without_trail_client_flag().default_speech_engine.as_deref(), Some("com.google.android.tts"));
}

#[test]
fn a_users_enabled_service_keeps_the_flag_as_read() {
    let read = settings(Some("com.example/.Service"), "1", None);

    assert_eq!(read.without_trail_client_flag(), read);
}

#[test]
fn an_unset_or_unreadable_speech_rate_is_the_normal_rate() {
    for (output, rate) in [("null\n", 100), ("", 100), ("0", 100), ("200\r\n", 200), ("800", 600), ("5", 10)] {
        assert_eq!(AndroidSpeechRateSetting::rate(output), rate, "{output:?}");
    }
}

#[test]
fn a_speech_rate_write_stays_inside_androids_slider() {
    assert_eq!(AndroidSpeechRateSetting::write_script(150), "settings put secure tts_default_rate 150");
    assert_eq!(AndroidSpeechRateSetting::write_script(1), "settings put secure tts_default_rate 10");
    assert_eq!(AndroidSpeechRateSetting::write_script(9_000), "settings put secure tts_default_rate 600");
}

fn with_volume(stored: &str) -> AndroidTalkBackSettings {
    AndroidTalkBackSettings::from_shell_output_with_speech_volume(&format!(
        "null\n0\ncom.google.android.tts\n{stored}\n"
    ))
}

#[test]
fn turning_talkback_on_writes_the_full_volume_before_the_service_that_reads_it() {
    let script = with_volume("null").enabling_talkback(AndroidTalkBackVariant::GOOGLE).write_script();
    assert!(
        script.starts_with(
            "settings put system volume_a11y_speaker 15; settings put secure enabled_accessibility_services "
        ),
        "{script}"
    );
}

#[test]
fn putting_settings_back_restores_the_volume_last_and_only_over_the_one_trail_wrote() {
    for (stored, write) in [
        ("null", "settings delete system volume_a11y_speaker >/dev/null".to_owned()),
        ("7", format!("settings put system volume_a11y_speaker {}", trail_android::AndroidShell::quote("7"))),
    ] {
        let script = with_volume(stored).write_script();
        let expected = format!("; if [ \"$(settings get system volume_a11y_speaker)\" = 15 ]; then {write}; fi");
        assert!(script.ends_with(&expected), "{script}");
    }
}

#[test]
fn a_volume_trail_does_not_manage_is_never_written() {
    let phone = AndroidTalkBackSettings::from_shell_output("null\n0\ncom.google.android.tts\n");
    assert!(!phone.write_script().contains("volume"));
    assert!(!phone.enabling_talkback(AndroidTalkBackVariant::GOOGLE).write_script().contains("volume"));
    // TalkBack the person turned on: the volume is theirs on an Emulator too.
    assert!(!with_volume("7").disabling_talkback().write_script().contains("volume"));
}

/// The record on disk is shared with the other Trail builds of this computer.
#[test]
fn a_restore_record_keeps_the_volume_in_the_shared_form_and_loads_without_one() {
    let saved = r#"{"accessibilityEnabled":"0","defaultSpeechEngine":"com.google.android.tts"}"#;
    assert_eq!(serde_json::from_str::<AndroidTalkBackSettings>(saved).unwrap().speech_volume, None);
    for (volume, form) in [
        (AndroidTalkBackSpeechVolume::Full {}, r#"{"full":{}}"#),
        (AndroidTalkBackSpeechVolume::original(None), r#"{"original":{}}"#),
        (AndroidTalkBackSpeechVolume::original(Some("7".to_owned())), r#"{"original":{"_0":"7"}}"#),
    ] {
        assert_eq!(serde_json::to_string(&volume).unwrap(), form);
        assert_eq!(serde_json::from_str::<AndroidTalkBackSpeechVolume>(form).unwrap(), volume);
    }
}

/// Android hides the on-screen keyboard while a keyboard with letters is plugged, and Trail's stays
/// plugged after a shortcut.
#[test]
fn the_shortcut_keyboard_has_every_shortcut_key_and_no_letter() {
    const LETTERS: std::ops::RangeInclusive<u8> = 0x04..=0x1D;
    // Usage and logical bounds of the key array, the last field of the descriptor. The bounds match:
    // a report carries the usage itself.
    let [.., 0x19, first, 0x29, last, 0x15, minimum, 0x25, maximum, 0x75, 0x08, 0x95, 0x06, 0x81, 0x00, 0xC0] =
        uhid_keyboard::REPORT_DESCRIPTOR
    else {
        panic!("no key array at the end of the descriptor")
    };
    assert_eq!((minimum, maximum), (first, last));
    assert!(last < *LETTERS.start() || first > *LETTERS.end(), "{first:#x}..={last:#x} has letters");
    for key in ["Enter", "Backspace", " ", "ArrowRight", "ArrowLeft", "ArrowDown", "ArrowUp"] {
        assert!((first..=last).contains(&uhid_keyboard::usage(key).unwrap()), "{key:?}");
    }
}
