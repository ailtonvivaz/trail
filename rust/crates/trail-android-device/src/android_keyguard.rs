//! The lock screen of a physical Android device, read in one `adb shell` round trip.
//!
//! Measured on the moto g54 (Android 15):
//! the lock screen up is `isKeyguardShowing=true` in `dumpsys window`, and `dumpsys trust` says
//! `deviceLocked=1` while a credential is still needed; the screen off is `mWakefulness=Dozing`
//! or `Asleep` in `dumpsys power`. Credential-encrypted storage stays available after the first
//! unlock, so `sys.user.0.ce_available` (what the emulator uses) does not see this lock.

use trail_device::DeviceLockState;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct AndroidKeyguardObservation {
    pub keyguard_showing: bool,
    /// `deviceLocked=` of the current user; `None` when the guest did not say.
    pub device_locked: Option<bool>,
    /// False while the screen is off; `None` when the guest did not say.
    pub screen_on: Option<bool>,
}

impl AndroidKeyguardObservation {
    /// The system window that covers the app while the lock screen is up.
    pub const KEYGUARD_OWNER: &'static str = "com.android.systemui";

    pub const SCREEN_MARKER: &'static str = "@@trail-keyguard:power";

    pub const SHELL_SCRIPT: &'static str = concat!(
        "dumpsys window 2>/dev/null | grep -m 1 -E 'isKeyguardShowing=|mKeyguardShowing='; ",
        "t=$(dumpsys trust 2>/dev/null | grep 'deviceLocked='); ",
        "echo \"$t\" | grep -m 1 '(current)' || echo \"$t\" | head -n 1; ",
        "echo '@@trail-keyguard:power'; ",
        "dumpsys power 2>/dev/null | grep -m 1 'mWakefulness='",
    );

    /// The lock screen covers the device (with or without a credential to enter): the user has
    /// to get past it, and Trail never does that on its own.
    pub fn lock_state(&self) -> DeviceLockState {
        if self.keyguard_showing { DeviceLockState::Locked } else { DeviceLockState::Unlocked }
    }

    /// `None` when the output does not carry the keyguard line (a guest that answered something
    /// else): the caller keeps what it knew.
    pub fn parse(output: &str) -> Option<Self> {
        let mut parts = output.split(Self::SCREEN_MARKER);
        let lock_part = parts.next().unwrap_or("");
        let power_part = parts.next().unwrap_or("");
        let keyguard_showing =
            ["isKeyguardShowing=", "mKeyguardShowing="].iter().find_map(|key| value(lock_part, key))? == "true";
        let device_locked = value(lock_part, "deviceLocked=").and_then(|token| match token {
            "1" | "true" => Some(true),
            "0" | "false" => Some(false),
            _ => None,
        });
        let screen_on = value(power_part, "mWakefulness=").map(|token| token == "Awake");
        Some(Self { keyguard_showing, device_locked, screen_on })
    }
}

/// The token right after `key`, up to the next space, comma or bracket.
fn value<'a>(text: &'a str, key: &str) -> Option<&'a str> {
    let rest = &text[text.find(key)? + key.len()..];
    let end = rest.find(|c: char| c.is_whitespace() || matches!(c, ',' | ')' | ']')).unwrap_or(rest.len());
    (end > 0).then(|| &rest[..end])
}
