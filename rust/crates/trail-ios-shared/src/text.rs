//! How this crate compares and trims the platform's text.

use unicode_normalization::UnicodeNormalization;

/// The same text, whether an accent is composed or decomposed.
pub(crate) fn same(a: &str, b: &str) -> bool {
    a == b || a.nfc().eq(b.nfc())
}

pub(crate) fn same_option(a: Option<&str>, b: Option<&str>) -> bool {
    match (a, b) {
        (Some(a), Some(b)) => same(a, b),
        (None, None) => true,
        _ => false,
    }
}

fn is_newline(character: char) -> bool {
    matches!(character, '\n'..='\r' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// Without the spaces and tabs around it; line breaks stay.
pub(crate) fn trim_blanks(text: &str) -> &str {
    text.trim_matches(|character: char| character.is_whitespace() && !is_newline(character))
}
