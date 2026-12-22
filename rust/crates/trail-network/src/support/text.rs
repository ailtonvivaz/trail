//! The text rules the traffic models validate with, so that trimming and control characters mean
//! the same on every side of the wire.

/// Whitespace and newlines: the Unicode separators, the C0 line controls, NEL and U+200B (zero
/// width space), which `char::is_whitespace` leaves out.
pub(crate) fn is_blank_scalar(character: char) -> bool {
    character.is_whitespace() || character == '\u{200B}'
}

pub(crate) fn trimmed(text: &str) -> &str {
    text.trim_matches(is_blank_scalar)
}

/// Whether trimming would change `text`.
pub(crate) fn is_trimmed(text: &str) -> bool {
    trimmed(text).len() == text.len()
}

/// Control and format characters (general categories `Cc` and `Cf`).
pub(crate) fn is_control_scalar(character: char) -> bool {
    matches!(u32::from(character),
        0x00..=0x1F | 0x7F..=0x9F | 0xAD | 0x600..=0x605 | 0x61C | 0x6DD | 0x70F
        | 0x890..=0x891 | 0x8E2 | 0x180E | 0x200B..=0x200F | 0x202A..=0x202E
        | 0x2060..=0x2064 | 0x2066..=0x206F | 0xFEFF | 0xFFF9..=0xFFFB | 0x110BD | 0x110CD
        | 0x13430..=0x1343F | 0x1BCA0..=0x1BCA3 | 0x1D173..=0x1D17A | 0xE0001
        | 0xE0020..=0xE007F)
}

pub(crate) fn contains_control(text: &str) -> bool {
    text.chars().any(is_control_scalar)
}

/// The first `count` characters of `text`.
pub(crate) fn prefix(text: &str, count: usize) -> &str {
    match text.char_indices().nth(count) {
        Some((index, _)) => &text[..index],
        None => text,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn trimming_counts_the_zero_width_space_and_control_counts_format_characters() {
        assert_eq!(trimmed("\u{200B} value\n"), "value");
        assert!(!is_trimmed(" value"));
        assert!(is_trimmed("value"));
        assert!(contains_control("a\u{200D}b"));
        assert!(contains_control("tab\t"));
        assert!(!contains_control("plain é"));
        assert_eq!(prefix("héllo", 2), "hé");
        assert_eq!(prefix("hi", 5), "hi");
    }
}
