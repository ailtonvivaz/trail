//! What a person can read and copy about an error besides its sentence: the code, the technical
//! message, the producer's details that are safe to show, the causes and the correlation id.
//!
//! Details carry the evidence that explains an error (`cause`, `reason`, `swipes`); they also can carry
//! what a person typed or a selector they wrote, so a detail is shown only when its key is not on the
//! sensitive list: the decision is made on the key the producer chose, never on the value.

use trail_base::TrailErrorDetail;

use crate::TrailClientError;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Line {
    pub key: String,
    pub value: String,
}

impl Line {
    pub fn new(key: impl Into<String>, value: impl Into<String>) -> Self {
        Self { key: key.into(), value: value.into() }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct TrailErrorReport {
    pub lines: Vec<Line>,
}

/// Keys that carry caller-supplied text, selectors, credentials, or raw process output.
const SENSITIVE_KEYS: [&str; 20] = [
    "pin",
    "selector",
    "value",
    "snapshotValue",
    "character",
    "unsupportedCharacter",
    "credential",
    "requestedValue",
    "rawValue",
    "header",
    "environment",
    "rpcMessage",
    "stderr",
    "labels",
    "metadata",
    "shown",
    "acceptedValues",
    "detail",
    "diagnostic",
    "displayName",
];
const SENSITIVE_KEY_CACHE: &str = "cacheKey";

/// A key containing one of these fragments is sensitive whatever its exact spelling.
const SENSITIVE_FRAGMENTS: [&str; 11] = [
    "text",
    "secret",
    "token",
    "password",
    "passcode",
    "credential",
    "cookie",
    "authorization",
    "query",
    "selector",
    "typed",
];

impl TrailErrorReport {
    pub const MAXIMUM_DETAILS: usize = 12;
    pub const MAXIMUM_VALUE_LENGTH: usize = 200;

    /// A daemon error: `code`, `message`, the printable details in the producer's order, `causes` and
    /// `correlationId`. Values are whole (one line each, never cut): this is what a person copies into
    /// a bug report.
    pub fn new(error: &TrailClientError) -> Self {
        let mut lines = vec![Line::new("code", error.code.as_str())];
        let message = Self::compact(&error.message, None);
        if !message.is_empty() {
            lines.push(Line::new("message", message));
        }
        lines.extend(Self::printable_details(&error.details, &[], None));
        if !error.causes.is_empty() {
            let causes: Vec<&str> = error.causes.iter().map(|cause| cause.as_str()).collect();
            lines.push(Line::new("causes", causes.join(", ")));
        }
        if !Self::is_placeholder(&error.correlation_id) {
            lines.push(Line::new("correlationId", error.correlation_id.clone()));
        }
        Self { lines }
    }

    /// `client`/`cli` mark errors raised before any request reached the daemon: no log line has them.
    pub fn is_placeholder(correlation_id: &str) -> bool {
        ["client", "cli"].contains(&correlation_id)
    }

    /// The report with more lines after its own (who copies it adds the app and system versions).
    #[must_use]
    pub fn appending(mut self, more: impl IntoIterator<Item = Line>) -> Self {
        self.lines.extend(more);
        self
    }

    /// One `key: value` per line: stable and searchable, the same keys the CLI prints.
    pub fn text(&self) -> String {
        let lines: Vec<String> = self.lines.iter().map(|line| format!("{}: {}", line.key, line.value)).collect();
        lines.join("\n")
    }

    /// Whether a detail with this key may be shown to a person.
    pub fn is_printable(key: &str) -> bool {
        if SENSITIVE_KEYS.contains(&key) || key == SENSITIVE_KEY_CACHE {
            return false;
        }
        let lowered = key.to_lowercase();
        !SENSITIVE_FRAGMENTS.iter().any(|fragment| lowered.contains(fragment))
    }

    /// The printable details, compacted, in the producer's order, at most `MAXIMUM_DETAILS`. `limit`
    /// caps each value (the CLI's one-line rendering); `None` keeps it whole.
    pub fn printable_details(details: &[TrailErrorDetail], excluding: &[&str], limit: Option<usize>) -> Vec<Line> {
        details
            .iter()
            .filter(|detail| !excluding.contains(&detail.key.as_str()) && Self::is_printable(&detail.key))
            .filter_map(|detail| {
                let value = Self::compact(&detail.value, limit);
                (!value.is_empty()).then(|| Line::new(detail.key.clone(), value))
            })
            .take(Self::MAXIMUM_DETAILS)
            .collect()
    }

    /// One line, trimmed, at most `limit` characters (`None`: whole).
    pub fn compact(value: &str, limit: Option<usize>) -> String {
        let single_line = value
            .split(['\n', '\r', '\u{0B}', '\u{0C}', '\u{85}', '\u{2028}', '\u{2029}'])
            .map(str::trim)
            .filter(|line| !line.is_empty())
            .collect::<Vec<_>>()
            .join(" ");
        match limit.and_then(|limit| single_line.char_indices().nth(limit)) {
            Some((end, _)) => format!("{}…", &single_line[..end]),
            None => single_line,
        }
    }
}
