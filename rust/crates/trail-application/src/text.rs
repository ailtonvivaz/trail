//! What counts as blank and as a control character in identifiers, names and URLs.

/// Unicode separators, line controls and U+200B (zero width space).
pub(crate) fn is_blank_scalar(c: char) -> bool {
    c.is_whitespace() || c == '\u{200B}'
}

pub(crate) fn trimmed(text: &str) -> &str {
    text.trim_matches(is_blank_scalar)
}

/// Control and format characters (general categories `Cc` and `Cf`).
pub(crate) fn is_control_scalar(c: char) -> bool {
    matches!(u32::from(c),
        0x00..=0x1F | 0x7F..=0x9F | 0xAD | 0x600..=0x605 | 0x61C | 0x6DD | 0x70F
        | 0x890..=0x891 | 0x8E2 | 0x180E | 0x200B..=0x200F | 0x202A..=0x202E
        | 0x2060..=0x2064 | 0x2066..=0x206F | 0xFEFF | 0xFFF9..=0xFFFB | 0x110BD | 0x110CD
        | 0x13430..=0x1343F | 0x1BCA0..=0x1BCA3 | 0x1D173..=0x1D17A | 0xE0001
        | 0xE0020..=0xE007F)
}
