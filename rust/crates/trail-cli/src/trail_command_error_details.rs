//! Which error details the command line prints beside the message, and how. The key rule is
//! `TrailErrorReport`'s, the same the Desktop shows and copies.

use trail_base::TrailErrorDetail;
use trail_client::TrailErrorReport;

/// Keys already rendered on their own line, or that never help a reader.
const HANDLED_ELSEWHERE: [&str; 1] = ["remediation"];

/// One `  key: value` line per printable detail, in the order the producer gave them.
pub fn lines(details: &[TrailErrorDetail]) -> Vec<String> {
    TrailErrorReport::printable_details(details, &HANDLED_ELSEWHERE, Some(TrailErrorReport::MAXIMUM_VALUE_LENGTH))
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn evidence_keys_print_one_line_each_in_producer_order() {
        let details = [TrailErrorDetail::new("reason", "stale"), TrailErrorDetail::new("candidateCount", "2")];
        assert_eq!(lines(&details), ["  reason: stale", "  candidateCount: 2"]);
    }

    #[test]
    fn keys_that_can_carry_typed_text_or_selectors_are_never_printed() {
        let details = [
            "selector",
            "value",
            "snapshotValue",
            "character",
            "credential",
            "pin",
            "typedText",
            "searchQuery",
            "authToken",
            "stderr",
            "header",
        ]
        .map(|key| TrailErrorDetail::new(key, "SECRET"));
        assert_eq!(lines(&details), Vec::<String>::new());
    }

    #[test]
    fn long_and_multi_line_values_collapse_to_one_bounded_line() {
        let details = [
            TrailErrorDetail::new("cause", "first\n  second\n\nthird"),
            TrailErrorDetail::new("reason", "x".repeat(500)),
            TrailErrorDetail::new("empty", "  "),
        ];
        let printed = lines(&details);
        assert_eq!(printed.len(), 2);
        assert_eq!(printed[0], "  cause: first second third");
        assert!(printed[1].chars().count() < 230 && printed[1].ends_with('…'));
    }

    #[test]
    fn the_refusal_lines_carry_the_effect_and_summary_only_when_the_details_have_them() {
        let details = [
            TrailErrorDetail::new("effect", "app.reset"),
            TrailErrorDetail::new("scope", "session"),
            TrailErrorDetail::new("summary", "Erases data.\nAll of it."),
        ];
        assert_eq!(
            confirmation_lines(&details),
            [
                "  effect: app.reset",
                "  summary: Erases data. All of it.",
                "  Nothing ran. To go ahead, run the command again with `--confirm`.",
            ]
        );
        assert_eq!(confirmation_lines(&[]).len(), 1);
    }
}
