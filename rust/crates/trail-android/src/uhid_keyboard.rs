//! Both Android providers send these USB boot keyboard reports through the system input filter,
//! where TalkBack can intercept the shortcut before the app receives it.

use trail_base::{TrailError, TrailErrorCode, TrailResult};

use crate::talkback::AndroidTalkBackShortcut;

/// The report of the USB HID boot keyboard (one modifier byte, one reserved byte, six key usages)
/// with only the keys of [`usage`], from Enter to the arrows. Without letters, Android does not take
/// it for a keyboard to type with, which would hide the on-screen keyboard while it is plugged.
pub const REPORT_DESCRIPTOR: [u8; 63] = [
    0x05, 0x01, 0x09, 0x06, 0xA1, 0x01, 0x05, 0x07, 0x19, 0xE0, 0x29, 0xE7, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95,
    0x08, 0x81, 0x02, 0x95, 0x01, 0x75, 0x08, 0x81, 0x01, 0x05, 0x08, 0x19, 0x01, 0x29, 0x05, 0x95, 0x05, 0x75, 0x01,
    0x91, 0x02, 0x95, 0x01, 0x75, 0x03, 0x91, 0x01, 0x05, 0x07, 0x19, 0x28, 0x29, 0x52, 0x15, 0x28, 0x25, 0x52, 0x75,
    0x08, 0x95, 0x06, 0x81, 0x00, 0xC0,
];

/// The reports of one chord: modifiers down, the key with them, the key up, everything up.
pub fn reports(shortcut: &AndroidTalkBackShortcut) -> TrailResult<[[u8; 8]; 4]> {
    let mut modifiers = 0;
    for modifier in shortcut.modifiers {
        modifiers |= modifier_bit(modifier)?;
    }
    let usage = usage(shortcut.key)?;
    Ok([report(modifiers, 0), report(modifiers, usage), report(modifiers, 0), report(0, 0)])
}

pub fn report(modifiers: u8, usage: u8) -> [u8; 8] {
    [modifiers, 0, usage, 0, 0, 0, 0, 0]
}

/// Left-hand modifier bits of the boot report.
pub fn modifier_bit(modifier: &str) -> TrailResult<u8> {
    match modifier {
        "Control" => Ok(0x01),
        "Shift" => Ok(0x02),
        "Alt" => Ok(0x04),
        "Meta" => Ok(0x08),
        _ => {
            Err(TrailError::new(TrailErrorCode::InputUnsupported, "Unsupported TalkBack shortcut modifier on Android.")
                .detail("modifier", modifier))
        }
    }
}

/// HID keyboard usages (USB HID Usage Tables, page 0x07).
pub fn usage(key: &str) -> TrailResult<u8> {
    match key {
        "Enter" => Ok(0x28),
        "Backspace" => Ok(0x2A),
        " " => Ok(0x2C),
        "ArrowRight" => Ok(0x4F),
        "ArrowLeft" => Ok(0x50),
        "ArrowDown" => Ok(0x51),
        "ArrowUp" => Ok(0x52),
        _ => Err(TrailError::new(TrailErrorCode::InputUnsupported, "Unsupported TalkBack shortcut key on Android.")
            .detail("key", key)),
    }
}
