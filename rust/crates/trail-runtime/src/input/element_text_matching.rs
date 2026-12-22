//! Text comparison for element queries, and the one rule for text the agent reads cut short.
//!
//! One rule for every surface that matches an element by its text (Perception, the iOS host
//! accessibility tree, the Android re-grounding), so the CLI, the MCP and the Desktop find the same
//! element.
//!
//! Exact first, always. The tolerant form (surrounding whitespace trimmed, Unicode NFC, case
//! folded) is only a fallback for a query the exact form found nothing for, and a caller accepts it
//! only when exactly one candidate is left. Developer identifiers are never compared tolerantly.

use std::borrow::Cow;

use trail_base::{TrailError, TrailErrorCode};
use unicode_segmentation::UnicodeSegmentation;

pub use trail_api::ElementMatchKind;

use crate::text::{composed, same, trimmed};

/// The exact comparison every surface uses: NFC on both sides, nothing else.
pub fn exact_match(candidate: Option<&str>, query: &str) -> bool {
    candidate.is_some_and(|c| same(c, query))
}

/// Trimmed, NFC, case folded without a locale, without private-use characters. An icon font draws
/// its glyphs from the Unicode private-use areas, and React Native puts them in the label: a
/// production app's "Pay in installments, \u{F1A9}" (the chevron) prints as a blank, so an agent
/// copying the visible text never matched it. A Unicode category, never a word of any language.
pub fn tolerant_key(text: &str) -> String {
    let visible: String = text.chars().filter(|&c| !is_private_use(c)).collect();
    // Lowercased scalar by scalar: no positional rules such as the Greek final sigma.
    let lowercased: String = composed(trimmed(&visible))
        .chars()
        .flat_map(char::to_lowercase)
        .collect();
    composed(&lowercased)
}

/// The Basic Multilingual Plane's private-use area and the two supplementary ones.
pub fn is_private_use(c: char) -> bool {
    matches!(u32::from(c), 0xE000..=0xF8FF | 0xF0000..=0xFFFFD | 0x10_0000..=0x10_FFFD)
}

pub fn tolerant_match(candidate: Option<&str>, query: &str) -> bool {
    let Some(candidate) = candidate else {
        return false;
    };
    let key = tolerant_key(query);
    // A query that is only whitespace has nothing left to compare; it never matches loosely.
    !key.is_empty() && tolerant_key(candidate) == key
}

/// `Exact` when any field matches exactly, else `Tolerant` when any matches loosely, else `None`.
pub fn match_fields(fields: &[Option<&str>], query: &str) -> Option<ElementMatchKind> {
    if fields.iter().any(|f| exact_match(*f, query)) {
        Some(ElementMatchKind::Exact)
    } else if fields.iter().any(|f| tolerant_match(*f, query)) {
        Some(ElementMatchKind::Tolerant)
    } else {
        None
    }
}

/// The error a tolerant search answers when more than one candidate is left. Only a unique tolerant
/// match is ever acted on; the caller is told to use the exact text instead. `details` come before
/// the count.
pub fn ambiguous_tolerant_match(candidate_count: usize, details: &[(&str, &str)]) -> TrailError {
    details
        .iter()
        .fold(
            TrailError::new(
                TrailErrorCode::TargetAmbiguous,
                "No element carries this exact text, and the case- and space-insensitive match \
                 found more than one. Use the exact text, an accessibility identifier, or a role.",
            ),
            |error, (key, value)| error.detail(*key, *value),
        )
        .detail("candidateCount", candidate_count.to_string())
        .detail("matchedBy", ElementMatchKind::Tolerant.as_str())
}

/// The one rule for text the agent reads cut short, and for matching a query against it.
///
/// Only the agent projection cuts text: the canonical snapshot, grounding and every match keep the
/// whole string. A query may repeat either the whole text or exactly the cut form the agent was
/// shown (the first 79 characters and `…`), so copying a long label from a snapshot works.
pub struct AgentTextClip;

impl AgentTextClip {
    /// Longest text the agent projection shows, in characters (grapheme clusters), as the lean
    /// render does.
    pub const MAXIMUM_CHARACTERS: usize = 80;
    pub const ELLIPSIS: char = '…';

    /// `text` cut to `limit` characters, the last one being `…`; the flag says whether it was cut.
    /// `limit` must be above 1.
    pub fn clip(text: &str, limit: usize) -> (Cow<'_, str>, bool) {
        // A string of at most `limit` bytes cannot hold more than `limit` characters.
        if text.len() <= limit || text.graphemes(true).nth(limit).is_none() {
            return (Cow::Borrowed(text), false);
        }
        let mut cut: String = text.graphemes(true).take(limit.saturating_sub(1)).collect();
        cut.push(Self::ELLIPSIS);
        (Cow::Owned(cut), true)
    }

    /// Whether `query` names `candidate`: the same text, or the cut form of it the agent saw.
    /// Compared in canonical composition so an accent typed decomposed still matches.
    pub fn matches(candidate: Option<&str>, query: &str) -> bool {
        let Some(candidate) = candidate else {
            return false;
        };
        if same(candidate, query) {
            return true;
        }
        let wanted = composed(query);
        if !wanted.ends_with(Self::ELLIPSIS) {
            return false;
        }
        let whole = composed(candidate);
        let (shown, clipped) = Self::clip(&whole, Self::MAXIMUM_CHARACTERS);
        clipped && shown == wanted
    }
}
