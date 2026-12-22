//! What a person can read and copy about an error besides its sentence: the code, the technical
//! message, the producer's details that are safe to show, the causes and the correlation id.
//!
//! One rule for the CLI and the apps. Details carry the evidence that explains an error (`cause`,
//! `reason`, `swipes`, `candidateCount`); they also can carry what a person typed or a selector they
//! wrote, so a detail is shown only when its key is not on the sensitive list: the decision is made on
//! the key the producer chose, never on the value.

use unicode_segmentation::UnicodeSegmentation;

use super::{TrailClientError, TrailErrorDetail};

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct TrailErrorReportLine {
    pub key: String,
    pub value: String,
}

impl TrailErrorReportLine {
    pub fn new(key: impl Into<String>, value: impl Into<String>) -> Self {
        Self {
            key: key.into(),
            value: value.into(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct TrailErrorReport {
    pub lines: Vec<TrailErrorReportLine>,
}

/// Keys that carry caller-supplied text, selectors, credentials, or raw process output.
const SENSITIVE_KEYS: [&str; 21] = [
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
    "cacheKey",
];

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

    pub fn new(lines: Vec<TrailErrorReportLine>) -> Self {
        Self { lines }
    }

    /// `client`/`cli` mark errors raised before any request reached the daemon: no log line has them.
    pub fn is_placeholder(correlation_id: &str) -> bool {
        correlation_id == "client" || correlation_id == "cli"
    }

    /// The report with more lines after its own (who copies it adds the app and system versions).
    pub fn appending(&self, more: Vec<TrailErrorReportLine>) -> Self {
        let mut lines = self.lines.clone();
        lines.extend(more);
        Self { lines }
    }

    /// One `key: value` per line: stable and searchable, the same keys the CLI prints.
    pub fn text(&self) -> String {
        self.lines
            .iter()
            .map(|line| format!("{}: {}", line.key, line.value))
            .collect::<Vec<_>>()
            .join("\n")
    }

    /// Whether a detail with this key may be shown to a person.
    pub fn is_printable(key: &str) -> bool {
        if SENSITIVE_KEYS.contains(&key) {
            return false;
        }
        let lowered = key.to_lowercase();
        !SENSITIVE_FRAGMENTS
            .iter()
            .any(|fragment| lowered.contains(fragment))
    }

    /// The printable details, compacted, in the producer's order, at most [`Self::MAXIMUM_DETAILS`].
    /// `limit` caps each value (the CLI's one-line rendering); `None` keeps it whole.
    pub fn printable_details(
        details: &[TrailErrorDetail],
        excluding: &[&str],
        limit: Option<usize>,
    ) -> Vec<TrailErrorReportLine> {
        let mut lines = Vec::new();
        for detail in details {
            if excluding.contains(&detail.key.as_str()) || !Self::is_printable(&detail.key) {
                continue;
            }
            let value = Self::compact(&detail.value, limit);
            if value.is_empty() {
                continue;
            }
            lines.push(TrailErrorReportLine::new(detail.key.clone(), value));
            if lines.len() == Self::MAXIMUM_DETAILS {
                break;
            }
        }
        lines
    }

    /// One line, trimmed, at most `limit` characters (`None`: whole).
    pub fn compact(value: &str, limit: Option<usize>) -> String {
        let single_line = value
            .split([
                '\n', '\r', '\u{B}', '\u{C}', '\u{85}', '\u{2028}', '\u{2029}',
            ])
            .map(|line| {
                line.trim_matches(|c: char| {
                    c.is_whitespace() && !matches!(c, '\n' | '\r') || c == '\u{200B}'
                })
            })
            .filter(|line| !line.is_empty())
            .collect::<Vec<_>>()
            .join(" ");
        match limit {
            Some(limit) => match single_line.grapheme_indices(true).nth(limit) {
                Some((end, _)) => format!("{}…", &single_line[..end]),
                None => single_line,
            },
            None => single_line,
        }
    }
}

/// A daemon error: `code`, `message`, the printable details in the producer's order, `causes` and
/// `correlationId`. Values are whole (one line each, never cut): this is what a person copies into a
/// bug report.
impl From<&TrailClientError> for TrailErrorReport {
    fn from(error: &TrailClientError) -> Self {
        let mut lines = vec![TrailErrorReportLine::new("code", error.code.as_str())];
        let message = Self::compact(&error.message, None);
        if !message.is_empty() {
            lines.push(TrailErrorReportLine::new("message", message));
        }
        lines.extend(Self::printable_details(&error.details, &[], None));
        if !error.causes.is_empty() {
            let causes: Vec<&str> = error.causes.iter().map(|cause| cause.as_str()).collect();
            lines.push(TrailErrorReportLine::new("causes", causes.join(", ")));
        }
        if !Self::is_placeholder(&error.correlation_id) {
            lines.push(TrailErrorReportLine::new(
                "correlationId",
                error.correlation_id.clone(),
            ));
        }
        Self { lines }
    }
}
