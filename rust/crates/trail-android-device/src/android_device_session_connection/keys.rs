//! Keys and buttons a physical device takes through `adb shell input`.

use trail_android::AndroidShell;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{HardwareButton, InputKey, PhysicalInputAction};

/// Keys for the lock screen's credential entry, which the keyguard takes where accessibility input
/// does not.
pub(super) struct AndroidLockScreenKeys;

impl AndroidLockScreenKeys {
    /// `None` for anything else, and for text `input text` cannot carry exactly: it reads `%s` as a
    /// space, so a `%` would type something else than the user's credential.
    pub(super) fn shell_command(action: &PhysicalInputAction) -> Option<String> {
        match action {
            // Printable ASCII only (what a PIN or password pad types), and no `%`.
            PhysicalInputAction::TypeFocused { text }
                if !text.is_empty() && !text.contains('%') && text.bytes().all(|byte| (0x20..0x7F).contains(&byte)) =>
            {
                Some(format!("input text {}", AndroidShell::quote(&text.replace(' ', "%s"))))
            }
            // `input keyevent` carries no meta state: a chord goes through scrcpy instead.
            PhysicalInputAction::PressKey { key, modifiers } if modifiers.is_empty() => {
                Some(format!("input keyevent {}", Self::key_code(*key)))
            }
            _ => None,
        }
    }

    /// `android.view.KeyEvent` codes.
    pub(super) fn key_code(key: InputKey) -> i32 {
        match key {
            InputKey::Return => 66,
            InputKey::DeleteBackward => 67,
            InputKey::Tab => 61,
            InputKey::Escape => 111,
            InputKey::Space => 62,
            InputKey::ArrowUp => 19,
            InputKey::ArrowDown => 20,
            InputKey::ArrowLeft => 21,
            InputKey::ArrowRight => 22,
        }
    }
}

/// Hardware buttons injected through `adb shell input keyevent`.
///
/// Android's `input keyevent` is atomic (short press or `--longpress`), so live down/up presses
/// measure the hold duration and dispatch `--longpress` once it crosses Android's standard 500 ms
/// long-press threshold (`ViewConfiguration.getLongPressTimeout`).
pub(super) struct AndroidDeviceHardwareButtons;

impl AndroidDeviceHardwareButtons {
    pub(super) const LONG_PRESS_THRESHOLD_MILLISECONDS: u64 = 500;
    pub(super) const LONG_PRESS_THRESHOLD_NANOSECONDS: u64 = Self::LONG_PRESS_THRESHOLD_MILLISECONDS * 1_000_000;

    /// `android.view.KeyEvent` codes: `VOLUME_UP` 24, `VOLUME_DOWN` 25, `POWER` 26, `CAMERA` 27.
    /// Android has no Action button.
    pub(super) fn key_code(button: HardwareButton) -> TrailResult<i32> {
        match button {
            HardwareButton::VolumeUp => Ok(24),
            HardwareButton::VolumeDown => Ok(25),
            HardwareButton::Power => Ok(26),
            HardwareButton::CameraControl => Ok(27),
            HardwareButton::Action => {
                Err(TrailError::new(TrailErrorCode::InputUnsupported, "This device has no such hardware button.")
                    .detail("button", button.as_str()))
            }
        }
    }

    pub(super) fn shell_command(key_code: i32, long_press: bool) -> String {
        if long_press { format!("input keyevent --longpress {key_code}") } else { format!("input keyevent {key_code}") }
    }
}

#[cfg(test)]
mod tests {
    use std::collections::HashSet;

    use trail_runtime::InputKeyModifier;

    use super::*;

    fn typed(text: &str) -> Option<String> {
        AndroidLockScreenKeys::shell_command(&PhysicalInputAction::TypeFocused { text: text.to_owned() })
    }

    #[test]
    fn a_credential_is_typed_only_when_the_shell_carries_it_exactly() {
        assert_eq!(typed("1234").as_deref(), Some("input text '1234'"));
        assert_eq!(typed("a b'c").as_deref(), Some(r"input text 'a%sb'\''c'"));
        for refused in ["", "50%", "senha\n", "ação"] {
            assert_eq!(typed(refused), None, "{refused:?}");
        }
    }

    #[test]
    fn a_plain_key_is_a_key_event_and_a_chord_is_not() {
        let key = |modifiers| PhysicalInputAction::PressKey { key: InputKey::Return, modifiers };
        assert_eq!(AndroidLockScreenKeys::shell_command(&key(HashSet::new())).as_deref(), Some("input keyevent 66"));
        assert_eq!(AndroidLockScreenKeys::shell_command(&key(HashSet::from([InputKeyModifier::Shift]))), None);
        assert_eq!(AndroidLockScreenKeys::shell_command(&PhysicalInputAction::Home), None);
    }

    #[test]
    fn a_long_press_says_so_and_a_missing_button_is_refused() {
        assert_eq!(AndroidDeviceHardwareButtons::shell_command(26, true), "input keyevent --longpress 26");
        assert_eq!(AndroidDeviceHardwareButtons::shell_command(24, false), "input keyevent 24");
        assert_eq!(
            AndroidDeviceHardwareButtons::key_code(HardwareButton::Action).unwrap_err().code,
            TrailErrorCode::InputUnsupported
        );
    }
}
