//! Text as the screen compares it.

use unicode_normalization::UnicodeNormalization as _;

/// Canonical equivalence: a composed accent and its decomposed form are the same text.
pub(crate) fn same(left: &str, right: &str) -> bool {
    left == right || left.nfc().eq(right.nfc())
}
