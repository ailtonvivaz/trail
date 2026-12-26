use trail_android::{AndroidLogLineFramer, FramedLine};
use trail_diagnostics::{LogBackfillProviderPayload, LogBackfillRequest, LogBackfillScope, LogSeverity};

use crate::*;

fn request(limit: i64) -> LogBackfillRequest {
    let mut request = LogBackfillRequest::with_defaults(LogBackfillScope::Device, None).unwrap();
    request.limit = limit;
    request
}

fn parse(output: &str) -> LogBackfillProviderPayload {
    AndroidLogBackfillParser.parse(output, &request(1_000))
}

fn messages(payload: &LogBackfillProviderPayload) -> Vec<&str> {
    payload.entries.iter().map(|entry| entry.message.as_str()).collect()
}

#[test]
fn threadtime_fields_map_without_losing_the_raw_line() {
    let raw = "2026-01-02 03:04:05.678  4321  8765 E Checkout Worker: failed: card declined";
    let payload = parse(&format!("{raw}\n"));
    let entry = &payload.entries[0];
    assert_eq!(entry.raw, raw);
    assert_eq!(entry.source_timestamp.as_deref(), Some("2026-01-02 03:04:05.678"));
    assert_eq!(entry.source_level.as_deref(), Some("E"));
    assert_eq!(entry.severity, LogSeverity::Error);
    assert_eq!(entry.tag.as_deref(), Some("Checkout Worker"));
    assert_eq!(entry.message, "failed: card declined");
    assert_eq!(entry.process_id, Some(4321));
    assert_eq!(entry.thread_id, Some(8765));
}

#[test]
fn every_android_priority_maps_to_a_severity() {
    for (level, severity) in [
        ("A", LogSeverity::Critical),
        ("F", LogSeverity::Critical),
        ("E", LogSeverity::Error),
        ("W", LogSeverity::Warning),
        ("I", LogSeverity::Info),
        ("D", LogSeverity::Debug),
        ("V", LogSeverity::Trace),
        ("S", LogSeverity::Unknown),
    ] {
        let payload = parse(&format!("01-02 03:04:05.678  10  11 {level} Tag: message"));
        assert_eq!(payload.entries[0].severity, severity, "{level}");
    }
}

#[test]
fn headers_are_ignored_continuations_survive_and_drops_are_explicit() {
    let output = "--------- beginning of main\n\
        \n\
        fatal exception continuation\n\
        01-02 03:04:05.678  10  11 I Tag: first\n\
        01-02 03:04:05.679  10  11 W Tag: second\n\
        01-02 03:04:05.680  10  11 I Tag: message-that-is-too-long";
    let payload = AndroidLogBackfillParser.parse_bounded(output, &request(1), 50);
    assert_eq!(messages(&payload), ["second"]);
    assert!(payload.truncated);
    assert_eq!(payload.dropped_line_count, 3);
    let codes: Vec<_> = payload.diagnostics.iter().map(|item| item.code.as_str()).collect();
    assert_eq!(codes, ["android_log_lines_oversized", "android_log_result_limited"]);
    let counts: Vec<_> = payload.diagnostics.iter().map(|item| item.fields[0].value.as_str()).collect();
    assert_eq!(counts, ["1", "2"]);
}

#[test]
fn brief_records_and_stack_trace_continuations_are_entries() {
    let payload = parse("D/Worker( 1234): detail\njava.lang.IllegalStateException: fatal exception\n");
    assert_eq!(messages(&payload), ["detail", "java.lang.IllegalStateException: fatal exception"]);
    let severities: Vec<_> = payload.entries.iter().map(|entry| entry.severity).collect();
    assert_eq!(severities, [LogSeverity::Debug, LogSeverity::Error]);
    assert_eq!(payload.entries[0].tag.as_deref(), Some("Worker"));
    assert_eq!(payload.dropped_line_count, 0);
}

#[test]
fn only_the_newest_bounded_entries_are_kept() {
    let output: Vec<String> =
        (0..5000).map(|index| format!("01-02 03:04:05.678  10  11 I Tag: message-{index}")).collect();
    let payload = AndroidLogBackfillParser.parse(&output.join("\n"), &request(3));
    assert_eq!(messages(&payload), ["message-4997", "message-4998", "message-4999"]);
    assert!(payload.truncated);
    assert_eq!(payload.dropped_line_count, 4997);
    let last = payload.diagnostics.last().unwrap();
    assert_eq!(last.code, "android_log_result_limited");
    assert_eq!((last.fields[0].key.as_str(), last.fields[0].value.as_str()), ("count", "4997"));
}

#[test]
fn crlf_and_blank_records_make_no_entries() {
    let payload = parse("01-02 03:04:05.678  10  11 I Tag: hello\r\n\r\n   \r\n");
    assert_eq!(messages(&payload), ["hello"]);
    assert_eq!(payload.dropped_line_count, 0);
}

fn frame(bytes: &[u8]) -> Vec<FramedLine> {
    let mut framer = AndroidLogLineFramer::new(4);
    let mut events = framer.consume(bytes);
    events.extend(framer.finish());
    events
}

#[test]
fn the_framer_reports_one_oversized_record_and_resumes_at_the_next_line() {
    let events = frame(b"12345\nok\r\n");
    assert_eq!(events, [FramedLine::Oversized, FramedLine::Line("ok".to_owned())]);
}

#[test]
fn a_crlf_does_not_make_an_exactly_bounded_line_oversized() {
    assert_eq!(frame(b"1234\r\n"), [FramedLine::Line("1234".to_owned())]);
}

#[test]
fn the_guest_clock_gives_the_logcat_cutoff() {
    let cutoff = |date, lookback| AndroidLogcatTime::cutoff_epoch(date, lookback);
    assert_eq!(cutoff("1785760144.119\n", 30).as_deref(), Some("1785760114.119"));
    assert_eq!(cutoff("100.005\n", 1).as_deref(), Some("99.005"));
    assert_eq!(cutoff("not-supported\n", 30), None);
    assert_eq!(cutoff("1.000\n", 2), None);
}
