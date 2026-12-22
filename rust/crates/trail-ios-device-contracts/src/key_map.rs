//! Text into HID keyboard usages (page 0x07) for an iPhone whose hardware keyboard layout is
//! U.S./ABC. Accented Latin letters go through Option dead keys (⌥E é, ⌥` à, ⌥I â, ⌥N ã, ⌥U ü,
//! ⌥C ç); the Indigo keyboard never puts iOS in "hardware keyboard" mode, so the software keyboard
//! stays on screen.

use std::collections::HashSet;

use trail_runtime::{InputKey, InputKeyModifier, InputKeyModifierExt};
use unicode_normalization::UnicodeNormalization;
use unicode_segmentation::UnicodeSegmentation;

/// One key press: modifiers held around a key.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosDeviceKeyStroke {
    pub modifiers: Vec<u16>,
    pub usage: u16,
}

impl IosDeviceKeyStroke {
    pub fn new(modifiers: Vec<u16>, usage: u16) -> Self {
        Self { modifiers, usage }
    }
}

/// A character (one user-perceived character) the U.S. layout cannot type.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosDeviceUntypeableCharacter {
    pub character: String,
}

impl std::fmt::Display for IosDeviceUntypeableCharacter {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("A character cannot be typed with the U.S. keyboard layout.")
    }
}

impl std::error::Error for IosDeviceUntypeableCharacter {}

pub struct IosDeviceKeyMap;

impl IosDeviceKeyMap {
    pub const LEFT_SHIFT: u16 = 0xE1;
    pub const LEFT_OPTION: u16 = 0xE2;

    /// A named key with `modifiers` held around it, in the stable modifier order.
    pub fn stroke(key: InputKey, modifiers: &HashSet<InputKeyModifier>) -> IosDeviceKeyStroke {
        IosDeviceKeyStroke::new(
            InputKeyModifier::ordered(modifiers).into_iter().map(InputKeyModifierExt::hid_usage).collect(),
            Self::usage(key),
        )
    }

    /// The usage of a named key.
    pub fn usage(key: InputKey) -> u16 {
        match key {
            InputKey::Return => 0x28,
            InputKey::Escape => 0x29,
            InputKey::DeleteBackward => 0x2A,
            InputKey::Tab => 0x2B,
            InputKey::Space => 0x2C,
            InputKey::ArrowRight => 0x4F,
            InputKey::ArrowLeft => 0x50,
            InputKey::ArrowDown => 0x51,
            InputKey::ArrowUp => 0x52,
        }
    }

    /// The strokes of `text`, or the first character that has none (emoji, a script other than
    /// Latin).
    pub fn strokes(text: &str) -> Result<Vec<IosDeviceKeyStroke>, IosDeviceUntypeableCharacter> {
        let mut all = Vec::new();
        for character in text.graphemes(true) {
            let more = Self::character_strokes(character)
                .ok_or_else(|| IosDeviceUntypeableCharacter { character: character.to_owned() })?;
            all.extend(more);
        }
        Ok(all)
    }

    /// The strokes that produce one user-perceived `character`, or `None` when the U.S. layout
    /// cannot type it.
    pub fn character_strokes(character: &str) -> Option<Vec<IosDeviceKeyStroke>> {
        // "\r\n" is one character: one Return.
        if character == "\r\n" {
            return Some(vec![IosDeviceKeyStroke::new(Vec::new(), 0x28)]);
        }
        if let Some((usage, shift)) = Self::character_usage(character) {
            let modifiers = if shift { vec![Self::LEFT_SHIFT] } else { Vec::new() };
            return Some(vec![IosDeviceKeyStroke::new(modifiers, usage)]);
        }
        let decomposed: Vec<char> = character.nfd().collect();
        let [base, mark] = decomposed[..] else { return None };
        match (base, mark) {
            ('c', '\u{327}') => return Some(vec![IosDeviceKeyStroke::new(vec![Self::LEFT_OPTION], 0x06)]),
            ('C', '\u{327}') => {
                return Some(vec![IosDeviceKeyStroke::new(vec![Self::LEFT_OPTION, Self::LEFT_SHIFT], 0x06)]);
            }
            _ => {}
        }
        let (usage, shift) = Self::character_usage(base.encode_utf8(&mut [0; 4]))?;
        let dead_key = match mark {
            '\u{301}' => 0x08, // acute: ⌥E
            '\u{300}' => 0x35, // grave: ⌥`
            '\u{302}' => 0x0C, // circumflex: ⌥I
            '\u{303}' => 0x11, // tilde: ⌥N
            '\u{308}' => 0x18, // diaeresis: ⌥U
            _ => return None,
        };
        Some(vec![
            IosDeviceKeyStroke::new(vec![Self::LEFT_OPTION], dead_key),
            IosDeviceKeyStroke::new(if shift { vec![Self::LEFT_SHIFT] } else { Vec::new() }, usage),
        ])
    }

    /// ASCII character → (usage, needs shift).
    pub fn character_usage(character: &str) -> Option<(u16, bool)> {
        let [byte] = character.as_bytes() else { return None };
        let value = u16::from(*byte);
        Some(match *byte {
            b'a'..=b'z' => (0x04 + value - 97, false),
            b'A'..=b'Z' => (0x04 + value - 65, true),
            b'1'..=b'9' => (0x1E + value - 49, false),
            b'0' => (0x27, false),
            b'\n' | b'\r' => (0x28, false),
            b'\t' => (0x2B, false),
            b' ' => (0x2C, false),
            b'-' => (0x2D, false),
            b'_' => (0x2D, true),
            b'=' => (0x2E, false),
            b'+' => (0x2E, true),
            b'[' => (0x2F, false),
            b'{' => (0x2F, true),
            b']' => (0x30, false),
            b'}' => (0x30, true),
            b'\\' => (0x31, false),
            b'|' => (0x31, true),
            b';' => (0x33, false),
            b':' => (0x33, true),
            b'\'' => (0x34, false),
            b'"' => (0x34, true),
            b'`' => (0x35, false),
            b'~' => (0x35, true),
            b',' => (0x36, false),
            b'<' => (0x36, true),
            b'.' => (0x37, false),
            b'>' => (0x37, true),
            b'/' => (0x38, false),
            b'?' => (0x38, true),
            b'!' => (0x1E, true),
            b'@' => (0x1F, true),
            b'#' => (0x20, true),
            b'$' => (0x21, true),
            b'%' => (0x22, true),
            b'^' => (0x23, true),
            b'&' => (0x24, true),
            b'*' => (0x25, true),
            b'(' => (0x26, true),
            b')' => (0x27, true),
            _ => return None,
        })
    }
}
