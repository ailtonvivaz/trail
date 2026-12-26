//! The text rules shared across the runtime, so that trimming, validation and equality mean the
//! same in every client of the daemon.

use unicode_normalization::UnicodeNormalization;

/// Whitespace and newlines as the protocol counts them: the Unicode separators, the C0 line
/// controls, NEL and U+200B (zero width space), which `char::is_whitespace` leaves out.
pub fn is_blank_scalar(c: char) -> bool {
    c.is_whitespace() || c == '\u{200B}'
}

pub fn trimmed(text: &str) -> &str {
    text.trim_matches(is_blank_scalar)
}

/// `text` trimmed, or `None` when nothing is left.
pub fn non_blank(text: &str) -> Option<&str> {
    Some(trimmed(text)).filter(|t| !t.is_empty())
}

pub fn has_text(text: Option<&str>) -> bool {
    text.is_some_and(|t| non_blank(t).is_some())
}

/// Control and format characters (general categories `Cc` and `Cf`).
pub fn is_control_scalar(c: char) -> bool {
    matches!(u32::from(c),
        0x00..=0x1F | 0x7F..=0x9F | 0xAD | 0x600..=0x605 | 0x61C | 0x6DD | 0x70F
        | 0x890..=0x891 | 0x8E2 | 0x180E | 0x200B..=0x200F | 0x202A..=0x202E
        | 0x2060..=0x2064 | 0x2066..=0x206F | 0xFEFF | 0xFFF9..=0xFFFB | 0x110BD | 0x110CD
        | 0x13430..=0x1343F | 0x1BCA0..=0x1BCA3 | 0x1D173..=0x1D17A | 0xE0001
        | 0xE0020..=0xE007F)
}

/// Canonical (NFC) form.
pub(crate) fn composed(text: &str) -> String {
    text.nfc().collect()
}

/// Equality up to Unicode canonical equivalence: an accent typed decomposed equals the
/// precomposed one. Identical bytes, the common case, allocate nothing.
pub(crate) fn same(a: &str, b: &str) -> bool {
    a == b || (!(a.is_ascii() && b.is_ascii()) && a.nfc().eq(b.nfc()))
}

pub(crate) fn same_option(a: Option<&str>, b: Option<&str>) -> bool {
    match (a, b) {
        (Some(a), Some(b)) => same(a, b),
        (None, None) => true,
        _ => false,
    }
}
