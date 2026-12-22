//! Splitting and trimming the way device output is read.

pub(crate) fn is_newline(c: char) -> bool {
    matches!(c, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// Without the spaces and tabs around it; newlines stay.
pub(crate) fn trim_blanks(text: &str) -> &str {
    text.trim_matches(|c: char| c.is_whitespace() && !is_newline(c))
}

/// At most `maximum_splits` splits on `separator`, runs of it counting once; what is left after the
/// last split is the last piece, as it is.
pub(crate) fn split_runs(text: &str, separator: char, maximum_splits: usize) -> Vec<&str> {
    let mut pieces = Vec::new();
    let mut start = 0;
    let mut splits = 0;
    if maximum_splits > 0 {
        for (index, character) in text.char_indices() {
            if character != separator {
                continue;
            }
            let piece = &text[start..index];
            start = index + character.len_utf8();
            if piece.is_empty() {
                continue;
            }
            pieces.push(piece);
            splits += 1;
            if splits == maximum_splits {
                break;
            }
        }
    }
    if start < text.len() {
        pieces.push(&text[start..]);
    }
    pieces
}

/// The longest prefix of `bytes` that is UTF-8, at most `limit` bytes long.
pub(crate) fn utf8_prefix(bytes: &[u8], limit: usize) -> Option<&str> {
    let mut prefix = &bytes[..bytes.len().min(limit)];
    loop {
        match std::str::from_utf8(prefix) {
            Ok(text) => return Some(text),
            Err(_) => prefix = &prefix[..prefix.len().checked_sub(1)?],
        }
    }
}

/// The start of `text`, at most `bytes` long.
pub(crate) fn head(text: &str, bytes: usize) -> &str {
    if text.len() <= bytes { text } else { utf8_prefix(text.as_bytes(), bytes).unwrap_or("") }
}
