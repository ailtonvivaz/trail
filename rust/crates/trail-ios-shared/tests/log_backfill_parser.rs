use trail_diagnostics::{
    LogBackfillLimits, LogBackfillProviderPayload, LogBackfillRequest, LogBackfillScope, LogSeverity,
};
use trail_ios_shared::IosLogBackfillParser;

fn parse(lines: &[&str], limit: i64, tail_discarded: i64) -> LogBackfillProviderPayload {
    let request = LogBackfillRequest::new(LogBackfillScope::Device, None, limit, 30, None).unwrap();
    let lines: Vec<String> = lines.iter().map(|line| (*line).to_owned()).collect();
    IosLogBackfillParser.parse(&lines, &request, LogBackfillLimits::MAXIMUM_RAW_LINE_BYTES, tail_discarded)
}

fn messages(payload: &LogBackfillProviderPayload) -> Vec<&str> {
    payload.entries.iter().map(|entry| entry.message.as_str()).collect()
}

#[test]
fn preserves_raw_ndjson_and_maps_apple_fields_to_neutral_logs() {
    let first = "  {\"timestamp\":\"2026-08-02T12:00:00Z\",\"messageType\":\"Error\",\"eventMessage\":\"first\",\"processImagePath\":\"/Applications/Trail Sample.app/Trail Sample\",\"subsystem\":\"com.example.trail\",\"category\":\"network\",\"processID\":42,\"threadIdentifier\":\"43\"}  \r";
    let second = "{\"messageType\":\"Debug\",\"eventMessage\":\"second\"}";
    let payload = parse(&[first, second, "{\"count\":2,\"finished\":1}"], 2, 0);

    assert_eq!(payload.entries.len(), 2);
    let entry = &payload.entries[0];
    assert_eq!(entry.raw, first);
    assert_eq!(entry.severity, LogSeverity::Error);
    assert_eq!(entry.source_timestamp.as_deref(), Some("2026-08-02T12:00:00Z"));
    assert_eq!(entry.source_level.as_deref(), Some("Error"));
    assert_eq!(entry.message, "first");
    assert_eq!(entry.process.as_deref(), Some("Trail Sample"));
    assert_eq!(entry.subsystem.as_deref(), Some("com.example.trail"));
    assert_eq!(entry.category.as_deref(), Some("network"));
    assert_eq!(entry.tag.as_deref(), Some("com.example.trail"));
    assert_eq!(entry.process_id, Some(42));
    assert_eq!(entry.thread_id, Some(43));
    assert_eq!(payload.entries[1].severity, LogSeverity::Debug);
    assert!(!payload.truncated);
    assert_eq!(payload.dropped_line_count, 0);
}

#[test]
fn keeps_events_that_only_resemble_the_control_trailer() {
    let payload = parse(
        &[
            "{\"count\":1,\"finished\":1,\"eventMessage\":\"real event\",\"messageType\":\"Info\"}",
            "{\"count\":1,\"finished\":1}",
        ],
        1,
        0,
    );
    assert_eq!(messages(&payload), ["real event"]);
    assert_eq!(payload.entries[0].severity, LogSeverity::Info);
    assert!(!payload.truncated);
    assert_eq!(payload.dropped_line_count, 0);
}

#[test]
fn ignores_only_the_exact_log_show_acquisition_event() {
    let own = "{\"processImagePath\":\"/usr/bin/log\",\"subsystem\":\"com.apple.log\",\"eventMessage\":\"log run noninteractively with args: 'log' 'show' --style ndjson\"}";
    let payload = parse(
        &["{\"eventMessage\":\"real event\",\"messageType\":\"Info\"}", own, "{\"count\":2,\"finished\":1}"],
        1,
        0,
    );
    assert_eq!(messages(&payload), ["real event"]);
    assert!(!payload.truncated);
    assert_eq!(payload.dropped_line_count, 0);
}

#[test]
fn near_matches_to_the_log_show_acquisition_event_remain_observable() {
    let payload = parse(
        &[
            "{\"processImagePath\":\"/usr/bin/logger\",\"subsystem\":\"com.apple.log\",\"eventMessage\":\"log run noninteractively args: 'log' 'show'\"}",
            "{\"processImagePath\":\"/usr/bin/log\",\"subsystem\":\"com.example.log\",\"eventMessage\":\"log run noninteractively args: 'log' 'show'\"}",
            "{\"processImagePath\":\"/usr/bin/log\",\"subsystem\":\"com.apple.log\",\"eventMessage\":\"prefix log run noninteractively args: 'log' 'show'\"}",
            "{\"processImagePath\":\"/usr/bin/log\",\"subsystem\":\"com.apple.log\",\"eventMessage\":\"log run noninteractively args: 'log' 'stream'\"}",
        ],
        4,
        0,
    );
    assert_eq!(
        messages(&payload),
        [
            "log run noninteractively args: 'log' 'show'",
            "log run noninteractively args: 'log' 'show'",
            "prefix log run noninteractively args: 'log' 'show'",
            "log run noninteractively args: 'log' 'stream'",
        ]
    );
    assert!(!payload.truncated);
    assert_eq!(payload.dropped_line_count, 0);
}

#[test]
fn counts_malformed_oversized_tail_dropped_and_result_limited_lines() {
    let oversized = "x".repeat(LogBackfillLimits::MAXIMUM_RAW_LINE_BYTES + 1);
    let payload = parse(
        &[
            "{\"eventMessage\":\"oldest\",\"messageType\":\"Info\"}",
            "{\"eventMessage\":\"middle\",\"messageType\":\"Notice\"}",
            "{\"eventMessage\":\"newest\",\"messageType\":\"Fault\"}",
            "not NDJSON",
            &oversized,
        ],
        2,
        2,
    );
    assert_eq!(messages(&payload), ["middle", "newest"]);
    let severities: Vec<LogSeverity> = payload.entries.iter().map(|entry| entry.severity).collect();
    assert_eq!(severities, [LogSeverity::Notice, LogSeverity::Critical]);
    assert!(payload.truncated);
    assert_eq!(payload.dropped_line_count, 5);
    let codes: Vec<&str> = payload.diagnostics.iter().map(|diagnostic| diagnostic.code.as_str()).collect();
    assert_eq!(
        codes,
        [
            "ios_simulator_log_tail_truncated",
            "ios_simulator_log_lines_malformed",
            "ios_simulator_log_lines_oversized",
            "ios_simulator_log_result_limited",
        ]
    );
}
