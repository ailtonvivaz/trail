//! Reads which screen the guest keeps out of capture (`FLAG_SECURE`) from one `adb shell` round
//! trip, so the Desktop can poll it while a mirror is live.
//!
//! `dumpsys window windows` lists every window top-most first (`Window #0` is on top), each block
//! carrying `package=`, the `fl=` flags (`SECURE` when the window is protected) and `isVisible=`.
//! The lock screen's credential entry (the bouncer) is the systemui `NotificationShade` window
//! turning `SECURE` (the clock lock screen is not secure and shows in the mirror); the fingerprint
//! sheet is the systemui `BiometricPrompt` window, and `dumpsys fingerprint` names the app that
//! asked for it (`Current operation: {… owner=<pkg> …}`). The credential type comes from
//! `dumpsys lock_settings` and is read only while the bouncer is up; nothing else of the lock
//! settings leaves the guest.
//!
//! The keyguard "Swipe up to continue" is the normal state after a fold or a screen-off:
//! `dumpsys window` says `isKeyguardShowing=true` and the `NotificationShade` window is visible
//! WITHOUT `FLAG_SECURE`. The credential type does NOT say whether one will be asked (Android's
//! fold grace period lets a swipe continue even with a PIN set); `dumpsys trust` `deviceLocked=`
//! does. Keyguard up + device not locked is reported as a `lockScreen` with the `swipe`
//! credential. Keyguard up + device locked + shade not secure yet (the clock screen of a secured
//! device) stays unreported: its capture shows the screen and the credential is not asked yet.

use std::collections::HashSet;

use trail_device::{ProtectedScreen, ProtectedScreenCredential, ProtectedScreenKind};

const LOCK_MARKER: &str = "@@trail-protected-screen:lock";
const BIOMETRIC_MARKER: &str = "@@trail-protected-screen:biometric";
const KEYBOARD_MARKER: &str = "@@trail-protected-screen:keyboard";
/// Printed inside the lock section when the guest says the keyguard is showing.
const KEYGUARD_TOKEN: &str = "@@trail-keyguard-showing";
/// Prefix of the `dumpsys trust` line of the current user (`deviceLocked=0|1`).
const DEVICE_LOCKED_KEY: &str = "deviceLocked=";

/// The guest-side script: the window list filtered to the lines the parser needs (block
/// boundaries, display, package, flags, visibility), then the credential type only while the shade
/// is secure and the fingerprint client only while the prompt window exists.
pub fn shell_script() -> String {
    [
        "w=$(dumpsys window windows | grep -E '^  [^ ]|^    mDisplayId=|package=|^      fl=|^    isVisible=');"
            .to_owned(),
        "echo \"$w\";".to_owned(),
        "k=$(dumpsys window | grep -m 1 -E 'isKeyguardShowing=true|mKeyguardShowing=true');".to_owned(),
        "if echo \"$w\" | sed -n '/ u0 NotificationShade}:/,/^  [^ ]/p' | grep -q ' SECURE' || echo \"$w\" | \
         grep -qE '/[^ ]*\\.(ConfirmLock|ConfirmDeviceCredential)[^ ]*}:' || [ -n \"$k\" ]; then"
            .to_owned(),
        format!("echo '{LOCK_MARKER}'; [ -n \"$k\" ] && echo '{KEYGUARD_TOKEN}';"),
        "dumpsys lock_settings | grep -m 1 'CredentialType:';".to_owned(),
        format!("if [ -n \"$k\" ]; then t=$(dumpsys trust | grep '{DEVICE_LOCKED_KEY}');"),
        "echo \"$t\" | grep -m 1 '(current)' || echo \"$t\" | head -n 1; fi;".to_owned(),
        "fi;".to_owned(),
        "case \"$w\" in *' u0 BiometricPrompt}:'*)".to_owned(),
        format!("echo '{BIOMETRIC_MARKER}'; dumpsys fingerprint | grep -m 1 'Current operation:';;"),
        "esac;".to_owned(),
        // The keyboard only matters over a secure window, so it is read only then.
        "if echo \"$w\" | grep -qE '^      fl=(.* )?SECURE( |$)'; then".to_owned(),
        format!("echo '{KEYBOARD_MARKER}'; dumpsys input_method | grep -m 1 'mInputShown=';"),
        "fi".to_owned(),
    ]
    .join(" ")
}

/// One window of `dumpsys window windows`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Window {
    pub index: i64,
    pub name: String,
    pub package_name: Option<String>,
    pub flags: HashSet<String>,
    pub is_visible: bool,
}

impl Window {
    pub fn is_secure(&self) -> bool {
        self.flags.contains("SECURE")
    }
}

struct Sections<'a> {
    windows: &'a str,
    lock: Option<&'a str>,
    biometric: Option<&'a str>,
}

/// The top-most visible secure window, classified; `None` when no visible window is secure.
///
/// `locked_keyguard_out_of_capture`: the capture is the device's own (`screencap`, scrcpy), where a
/// locked device's keyguard is black even with no window flagged `SECURE` (a physical device). The
/// Emulator's host composition shows that keyguard, so it reports only the bouncer there.
pub fn protected_screen(output: &str, locked_keyguard_out_of_capture: bool) -> Option<ProtectedScreen> {
    let (output, keyboard_shown) = match output.split_once(KEYBOARD_MARKER) {
        Some((before, after)) => (before, after.contains("mInputShown=true")),
        None => (output, false),
    };
    let mut screen = screen_without_keyboard(output, locked_keyguard_out_of_capture)?;
    screen.keyboard_shown = keyboard_shown;
    Some(screen)
}

fn screen_without_keyboard(output: &str, locked_keyguard_out_of_capture: bool) -> Option<ProtectedScreen> {
    use ProtectedScreenKind::{Application, BiometricPrompt, CredentialConfirmation, LockScreen};
    let sections = split(output);
    let all_windows = windows(sections.windows);
    let top = all_windows.iter().filter(|window| window.is_visible && window.is_secure()).min_by_key(|w| w.index);
    let Some(top) = top else {
        return keyguard_without_secure_flag(&sections, &all_windows, locked_keyguard_out_of_capture);
    };
    let screen = |kind, credential, package_name| ProtectedScreen::new(kind, credential, package_name, false);
    Some(match top.name.as_str() {
        "NotificationShade" => screen(LockScreen, sections.lock.and_then(credential), None),
        "BiometricPrompt" => screen(BiometricPrompt, None, sections.biometric.and_then(biometric_owner)),
        name if is_credential_confirmation(name) => {
            screen(CredentialConfirmation, sections.lock.and_then(credential), None)
        }
        name => screen(Application, None, top.package_name.clone().or_else(|| package_name_of_window(name))),
    })
}

/// The keyguard up with no window flagged `SECURE`: the visible shade. Over a device that is not
/// locked it is the swipe lock screen. Over a locked one, where the capture is the device's own, it
/// is the credential's lock screen when that credential is a pattern (or unknown): the window
/// manager keeps that keyguard out of capture without the flag (`WindowState.isSecureLocked`).
/// `None` when the guest did not say the keyguard shows, the shade is not visible, or the trust
/// service did not say whether the device is locked.
fn keyguard_without_secure_flag(
    sections: &Sections<'_>,
    windows: &[Window],
    locked_keyguard_out_of_capture: bool,
) -> Option<ProtectedScreen> {
    let lock = sections.lock.filter(|lock| lock.contains(KEYGUARD_TOKEN))?;
    if !windows.iter().any(|window| window.name == "NotificationShade" && window.is_visible) {
        return None;
    }
    let lock_screen = |credential| {
        Some(ProtectedScreen::new(ProtectedScreenKind::LockScreen, credential, None, false))
    };
    if !device_locked(lock)? {
        return lock_screen(Some(ProtectedScreenCredential::Swipe));
    }
    if !locked_keyguard_out_of_capture {
        return None;
    }
    // With a PIN or password the same device shows its clock lock screen in every capture and
    // flags the shade `SECURE` once the entry is up. Only the entry is hidden, and that one is
    // read from the flag.
    match credential(lock) {
        Some(ProtectedScreenCredential::Pin | ProtectedScreenCredential::Password) => None,
        other => lock_screen(other),
    }
}

/// The window blocks of the dump, in dump order. A block starts at `  Window #N Window{…}:` and
/// ends at the next line indented by two spaces only, so later sections that repeat a window
/// (`Hiding System Alert Windows:`) never count as a second one.
pub fn windows(text: &str) -> Vec<Window> {
    let mut result = Vec::new();
    let mut current: Option<Window> = None;
    for line in text.split('\n').filter(|line| !line.is_empty()) {
        let line = line.strip_suffix('\r').unwrap_or(line);
        if is_section_line(line) {
            result.extend(current.take());
            current = header(line).map(|(index, name)| Window {
                index,
                name,
                package_name: None,
                flags: HashSet::new(),
                is_visible: false,
            });
            continue;
        }
        let Some(window) = current.as_mut() else { continue };
        let trimmed = line.trim_start_matches(' ');
        if let Some(flags) = trimmed.strip_prefix("fl=").filter(|_| window.flags.is_empty()) {
            window.flags = flags.split(' ').filter(|flag| !flag.is_empty()).map(str::to_owned).collect();
        } else if let Some(visible) = trimmed.strip_prefix("isVisible=") {
            window.is_visible = visible.starts_with("true");
        } else if window.package_name.is_none()
            && let Some(value) = field("package=", trimmed)
        {
            window.package_name = Some(value.to_owned());
        }
    }
    result.extend(current);
    result
}

/// Android's own "confirm your credential" screens: Settings' `ConfirmLockPassword`,
/// `ConfirmLockPattern` (and their `$InternalActivity`), and `ConfirmDeviceCredentialActivity` that
/// apps open through KeyguardManager. AOSP class names, stable on the Emulator's images.
pub fn is_credential_confirmation(window_name: &str) -> bool {
    let Some((_, activity)) = window_name.split_once('/') else { return false };
    let class_name = activity.split('.').filter(|part| !part.is_empty()).next_back().unwrap_or("");
    class_name.starts_with("ConfirmLock") || class_name.starts_with("ConfirmDeviceCredential")
}

/// `... deviceLocked=1` (or `true`) of `dumpsys trust`; `None` when the line is missing.
pub fn device_locked(text: &str) -> Option<bool> {
    let value = text.split('\n').find_map(|line| line.split_once(DEVICE_LOCKED_KEY))?.1;
    let end = value.find(|c: char| !c.is_alphanumeric()).unwrap_or(value.len());
    match value[..end].to_lowercase().as_str() {
        "1" | "true" => Some(true),
        "0" | "false" => Some(false),
        _ => None,
    }
}

/// `CredentialType: PIN` (also `Password`, `Pattern`).
pub fn credential(text: &str) -> Option<ProtectedScreenCredential> {
    let value = text.split('\n').find_map(|line| line.split_once("CredentialType:"))?.1;
    match value.trim().to_lowercase().as_str() {
        "pin" => Some(ProtectedScreenCredential::Pin),
        "password" => Some(ProtectedScreenCredential::Password),
        "pattern" => Some(ProtectedScreenCredential::Pattern),
        _ => None,
    }
}

/// The `owner=` of `Current operation: {… owner=com.example, …}`; `None` when no client.
pub fn biometric_owner(text: &str) -> Option<String> {
    let line = text.split('\n').find(|line| line.contains("Current operation:"))?;
    field("owner=", line).map(str::to_owned)
}

fn split(output: &str) -> Sections<'_> {
    let (mut windows, biometric) = match output.split_once(BIOMETRIC_MARKER) {
        Some((before, after)) => (before, Some(after)),
        None => (output, None),
    };
    let mut lock = None;
    if let Some((before, after)) = windows.split_once(LOCK_MARKER) {
        lock = Some(after);
        windows = before;
    }
    Sections { windows, lock, biometric }
}

/// Two-space indented lines open a top-level entry of the dump (a window or another section).
fn is_section_line(line: &str) -> bool {
    line.starts_with("  ") && !line.starts_with("   ")
}

/// `  Window #7 Window{b46a29e u0 com.example.app/com.example.app.MainActivity}:`
fn header(line: &str) -> Option<(i64, String)> {
    let after_hash = line.trim_start_matches(' ').strip_prefix("Window #")?;
    let digits = after_hash.find(|c: char| !c.is_ascii_digit()).unwrap_or(after_hash.len());
    let index = after_hash[..digits].parse().ok()?;
    let open = after_hash.find('{')?;
    let close = after_hash.rfind('}')?;
    if open >= close {
        return None;
    }
    // `{<hash> u<user> <name>}`: the name may itself contain spaces (window titles).
    let mut rest = after_hash[open + 1..close].trim_start_matches(' ');
    for _ in 0..2 {
        rest = rest.split_once(' ')?.1.trim_start_matches(' ');
    }
    (!rest.is_empty()).then(|| (index, rest.to_owned()))
}

/// The value after `key` up to the next space or comma.
fn field<'a>(key: &str, line: &'a str) -> Option<&'a str> {
    let (_, rest) = line.split_once(key)?;
    let end = rest.find([' ', ',', '}']).unwrap_or(rest.len());
    (end > 0).then(|| &rest[..end])
}

/// `com.example/com.example.Activity` → `com.example`; `None` for system window names.
fn package_name_of_window(name: &str) -> Option<String> {
    let (package, _) = name.split_once('/')?;
    (!package.is_empty()).then(|| package.to_owned())
}
