//! Which error details the command line prints beside the message, and how. The key rule is
//! `TrailErrorReport`'s, the same the Desktop shows and copies.

use trail_base::TrailErrorDetail;
use trail_client::TrailErrorReport;

/// Keys already rendered on their own line, or that never help a reader.
const HANDLED_ELSEWHERE: [&str; 1] = ["remediation"];

/// One `  key: value` line per printable detail, in the order the producer gave them.
pub fn lines(details: &[TrailErrorDetail]) -> Vec<String> {
    TrailErrorReport::printable_details(details, &HANDLED_ELSEWHERE, Some(TrailErrorReport::MAXIMUM_DETAILS))
        .into_iter()
        .map(|line| format!("  {}: {}", line.key, line.value))
        .collect()
}

/// What a `confirmation_required` refusal prints: the effect, the summary of what would happen,
/// and the way to go ahead. Nothing ran. `effect` and `summary` are producer-written (never typed
/// text), so they are safe to print.
pub fn confirmation_lines(details: &[TrailErrorDetail]) -> Vec<String> {
    let value = |key: &str| {
        details
            .iter()
            .find(|detail| detail.key == key)
            .map(|detail| TrailErrorReport::compact(&detail.value, Some(TrailErrorReport::MAXIMUM_VALUE_LENGTH)))
            .filter(|value| !value.is_empty())
    };
    let mut lines = Vec::new();
    for key in ["effect", "summary"] {
        if let Some(value) = value(key) {
            lines.push(format!("  {key}: {value}"));
        }
    }
    lines.push("  Nothing ran. To go ahead, run the command again with `--confirm`.".to_owned());
    lines
}
