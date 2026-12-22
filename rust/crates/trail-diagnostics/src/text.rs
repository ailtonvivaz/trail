//! Small text rules shared by the models.

use unicode_segmentation::UnicodeSegmentation;

/// `None` for a missing or blank string: an empty field says nothing.
pub(crate) fn non_empty(value: Option<String>) -> Option<String> {
    value.filter(|value| !value.trim().is_empty())
}

/// The first `count` user-perceived characters of `value`.
pub(crate) fn prefix_characters(value: &str, count: usize) -> String {
    value.graphemes(true).take(count).collect()
}

/// `value` cut to at most `bytes` UTF-8 bytes, on a character boundary.
pub(crate) fn prefix_bytes(value: &str, bytes: usize) -> String {
    if value.len() <= bytes {
        return value.to_owned();
    }
    let mut used = 0;
    value
        .graphemes(true)
        .take_while(|character| {
            used += character.len();
            used <= bytes
        })
        .collect()
}
