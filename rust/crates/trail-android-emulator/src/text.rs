//! Text rules shared by the files this crate reads: what ends a line and what trims one.

/// A character that ends a line: LF, CR, VT, FF, NEL and the Unicode line and paragraph separators.
pub(crate) fn is_newline(character: char) -> bool {
    matches!(character, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// Whitespace inside a line: tab and the space separators, never a line end.
pub(crate) fn is_horizontal_whitespace(character: char) -> bool {
    character == '\t' || (character.is_whitespace() && !is_newline(character))
}

pub(crate) fn trim_horizontal(text: &str) -> &str {
    text.trim_matches(is_horizontal_whitespace)
}

/// The non-empty lines of `text`, split on every line end.
pub(crate) fn lines(text: &str) -> impl Iterator<Item = &str> {
    text.split(is_newline).filter(|line| !line.is_empty())
}
