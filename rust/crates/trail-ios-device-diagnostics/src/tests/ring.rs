use std::sync::Arc;
use std::time::{Duration, SystemTime};

use trail_diagnostics::{
    LogBackfillLimits, LogBackfillProviderPayload, LogBackfillRequest, LogBackfillScope, LogFollowRequest,
};
use trail_ios_device_contracts::*;

use super::support::*;
use crate::{IosDeviceDiagnosticsProvider, IosDeviceLogRing, IosDeviceLogRingRead, IosDeviceToolsPolicy};

fn start() -> SystemTime {
    at(1_764_000_000)
}

fn lines(messages: &[&str]) -> IosDeviceLogBatch {
    batch(
        messages
            .iter()
            .enumerate()
            .map(|(index, message)| {
                let mut entry = log_entry(412, "info", message);
                entry.timestamp_micros = 1_764_000_000_000_000 + index as i64 * 1_000;
                entry
            })
            .collect(),
    )
}

fn line(pid: u32, process: &str, path: String, message: &str) -> IosDeviceLogEntry {
    let mut entry = log_entry(pid, "info", message);
    entry.process = process.to_owned();
    entry.process_path = path;
    entry
}

fn ring_with_lines(clock: &TestClock, maximum_lines: usize) -> IosDeviceLogRing {
    IosDeviceLogRing::new(maximum_lines, 16 * 1_024 * 1_024, clock.closure())
}

fn ring(clock: &TestClock) -> IosDeviceLogRing {
    ring_with_lines(clock, 20_000)
}

fn device_request(limit: i64, lookback: i64) -> LogBackfillRequest {
    LogBackfillRequest::new(LogBackfillScope::Device, None, limit, lookback, None).unwrap()
}

fn application_request(lookback: i64) -> LogBackfillRequest {
    LogBackfillRequest::new(
        LogBackfillScope::Application,
        Some("com.example.app".to_owned()),
        LogBackfillLimits::DEFAULT_LIMIT,
        lookback,
        None,
    )
    .unwrap()
}

fn backfill(ring: &IosDeviceLogRing, clock: &TestClock, request: &LogBackfillRequest) -> LogBackfillProviderPayload {
    let since = clock.now() - Duration::from_secs(request.lookback_seconds as u64);
    let read = ring.read(since, None, None, request.limit as usize);
    IosDeviceDiagnosticsProvider::backfill_payload(read, request, since)
}

fn messages(payload: &LogBackfillProviderPayload) -> Vec<&str> {
    payload.entries.iter().map(|entry| entry.message.as_str()).collect()
}

fn read_messages(read: &IosDeviceLogRingRead) -> Vec<&str> {
    read.entries.iter().map(|entry| entry.message.as_str()).collect()
}

fn codes(payload: &LogBackfillProviderPayload) -> Vec<&str> {
    payload.diagnostics.iter().map(|diagnostic| diagnostic.code.as_str()).collect()
}

#[test]
fn a_lookback_past_the_coverage_is_partial() {
    let clock = TestClock::new(start());
    let ring = ring(&clock);
    ring.begin(None);
    ring.append_batch(&lines(&["a"]));
    clock.advance(20);
    ring.append_batch(&lines(&["b"]));
    clock.advance(19);
    ring.append_batch(&lines(&["c"]));
    clock.advance(1);

    let payload = backfill(&ring, &clock, &device_request(LogBackfillLimits::DEFAULT_LIMIT, 300));
    assert_eq!(messages(&payload), ["a", "b", "c"]);
    assert_eq!(payload.coverage_start, Some(start()));
    assert!(!payload.truncated);
    assert_eq!(codes(&payload), ["ios_device_log_backfill_partial"]);
    let field = |key: &str| {
        payload.diagnostics[0].fields.iter().find(|field| field.key == key).map(|field| field.value.as_str())
    };
    assert_eq!(field("requestedSeconds"), Some("300"));
    assert_eq!(field("coveredSeconds"), Some("40"));
}

#[test]
fn a_lookback_inside_the_coverage_is_not_partial() {
    let clock = TestClock::new(start());
    let ring = ring(&clock);
    ring.begin(None);
    ring.append_batch(&lines(&["a"]));
    clock.advance(60);
    let payload = backfill(&ring, &clock, &device_request(LogBackfillLimits::DEFAULT_LIMIT, 30));
    assert!(payload.entries.is_empty());
    assert!(payload.diagnostics.is_empty());
    assert_eq!(payload.coverage_start, Some(start()));
}

#[test]
fn with_no_feed_coverage_starts_at_the_read() {
    let clock = TestClock::new(start());
    let ring = ring(&clock);
    let feed = ring.begin(None);
    ring.append_batch(&lines(&["a"]));
    ring.end(feed);
    clock.advance(10);
    let read = ring.read(start(), None, None, 10);
    assert_eq!(read_messages(&read), ["a"]);
    assert_eq!(read.coverage_start, clock.now());
}

#[test]
fn a_process_feed_covers_its_own_pid_only() {
    let clock = TestClock::new(start());
    let ring = ring(&clock);
    ring.begin(Some(412));
    clock.advance(5);
    let coverage = |pid| ring.read(start(), pid, None, 1).coverage_start;
    assert_eq!(coverage(Some(412)), start());
    assert_eq!(coverage(Some(999)), clock.now());
    assert_eq!(coverage(None), clock.now());
    ring.begin(None);
    assert_eq!(coverage(Some(999)), clock.now());
}

#[test]
fn the_ring_keeps_the_newest_lines_and_coverage_moves_past_the_dropped() {
    let clock = TestClock::new(start());
    let ring = ring_with_lines(&clock, 3);
    ring.begin(None);
    clock.advance(1);
    for message in ["1", "2", "3"] {
        ring.append_batch(&lines(&[message]));
        clock.advance(1);
    }
    ring.append_batch(&lines(&["4"]));
    let read = ring.read(start(), None, None, 10);
    assert_eq!(read_messages(&read), ["2", "3", "4"]);
    assert!(read.coverage_start > start());
}

#[test]
fn the_limit_keeps_the_newest_and_counts_the_rest() {
    let clock = TestClock::new(start());
    let ring = ring(&clock);
    ring.begin(None);
    ring.append_batch(&lines(&["1", "2", "3", "4", "5"]));
    let payload = backfill(&ring, &clock, &device_request(2, 30));
    assert_eq!(messages(&payload), ["4", "5"]);
    assert_eq!(payload.dropped_line_count, 3);
    assert!(payload.truncated);
}

#[test]
fn the_same_line_from_two_feeds_is_kept_once() {
    let clock = TestClock::new(start());
    let ring = ring(&clock);
    ring.begin(None);
    ring.begin(Some(412));
    ring.append_batch(&lines(&["same"]));
    ring.append_batch(&lines(&["same"]));
    assert_eq!(ring.read(start(), None, None, 10).entries.len(), 1);
}

#[test]
fn a_line_over_the_public_bounds_is_counted_as_dropped() {
    let clock = TestClock::new(start());
    let ring = ring(&clock);
    ring.begin(None);
    let long = "x".repeat(LogBackfillLimits::MAXIMUM_MESSAGE_BYTES + 1);
    ring.append_batch(&lines(&[&long, "ok"]));
    let payload = backfill(&ring, &clock, &device_request(LogBackfillLimits::DEFAULT_LIMIT, 30));
    assert_eq!(messages(&payload), ["ok"]);
    assert_eq!(payload.dropped_line_count, 1);
}

#[tokio::test]
async fn an_open_follow_feeds_the_ring_without_the_archive() {
    let clock = TestClock::new(start());
    let fake = FakeDevice::default();
    let ring = IosDeviceLogRing::of(&fake, &IosDeviceToolsPolicy::default(), &clock.closure());
    let subscription = IosDeviceDiagnosticsProvider::open_follow(
        &LogFollowRequest::new(LogBackfillScope::Device, None, None).unwrap(),
        &fake,
        &device_id(),
        Some(ring.clone()),
    )
    .await
    .unwrap();
    fake.push_batch(&lines(&["one", "two"]));
    clock.advance(40);

    let request = device_request(LogBackfillLimits::DEFAULT_LIMIT, 300);
    let since = clock.now() - Duration::from_secs(300);
    let payload = backfill(&ring, &clock, &request);
    assert_eq!(messages(&payload), ["one", "two"]);
    assert_eq!(codes(&payload), ["ios_device_log_backfill_partial"]);
    assert!(fake.record(|record| record.archives.is_empty()));

    subscription.close().await;
    // After the follow closed the ring stops claiming to see the device.
    clock.advance(5);
    assert_eq!(ring.read(since, None, None, 10).coverage_start, clock.now());
    assert!(fake.record(|record| record.archives.is_empty()));
}

#[test]
fn the_ring_belongs_to_the_connections_generation() {
    let clock = TestClock::new(start()).closure();
    let fake = FakeDevice::default();
    let policy = IosDeviceToolsPolicy::default();
    let first = IosDeviceLogRing::of(&fake, &policy, &clock);
    let second = IosDeviceLogRing::of(&fake, &policy, &clock);
    let other = IosDeviceLogRing::of(&FakeDevice::default(), &policy, &clock);
    assert!(Arc::ptr_eq(&first, &second));
    assert!(!Arc::ptr_eq(&first, &other));
}

#[test]
fn an_app_backfill_keeps_the_lines_of_the_exited_process_only() {
    let clock = TestClock::new(start());
    let ring = ring(&clock);
    let feed = ring.begin(Some(412));
    ring.append_batch(&batch(vec![
        line(412, "Example", format!("{EXAMPLE_APP_PATH}/Example"), "before exit"),
        line(900, "Share", format!("{EXAMPLE_APP_PATH}/PlugIns/Share.appex/Share"), "extension line"),
        line(901, "Other", "/private/var/containers/Bundle/Application/Y/Other.app/Other".into(), "other app line"),
    ]));
    clock.advance(20);
    // The process exited, so the companion ended its pid feed.
    ring.end(feed);
    clock.advance(5);

    let request = application_request(300);
    let since = clock.now() - Duration::from_secs(300);
    let read = ring.read(since, None, Some(EXAMPLE_APP_PATH), request.limit as usize);
    let payload = IosDeviceDiagnosticsProvider::backfill_payload(read, &request, since);
    assert_eq!(messages(&payload), ["before exit"]);
    assert_eq!(payload.coverage_start, Some(clock.now()));
    assert_eq!(codes(&payload), ["ios_device_log_backfill_partial"]);
}

#[test]
fn an_app_backfill_includes_the_lines_of_the_crashed_pid() {
    let clock = TestClock::new(start());
    let ring = ring(&clock);
    let first = ring.begin(Some(412));
    ring.append_batch(&batch(vec![line(412, "Example", format!("{EXAMPLE_APP_PATH}/Example"), "crashing line")]));
    ring.end(first);
    clock.advance(2);
    ring.begin(Some(500));
    ring.append_batch(&batch(vec![line(500, "Example", format!("{EXAMPLE_APP_PATH}/Example"), "relaunched line")]));

    let read = ring.read(clock.now() - Duration::from_secs(30), Some(500), Some(EXAMPLE_APP_PATH), 10);
    assert_eq!(read_messages(&read), ["crashing line", "relaunched line"]);
    assert_eq!(read.coverage_start, start() + Duration::from_secs(2));
}

#[test]
fn a_closed_app_with_no_entries_returns_an_empty_payload() {
    let clock = TestClock::new(start());
    let ring = ring(&clock);
    let request = application_request(60);
    let since = clock.now() - Duration::from_secs(60);
    let read = ring.read(since, None, Some(EXAMPLE_APP_PATH), request.limit as usize);
    let payload = IosDeviceDiagnosticsProvider::backfill_payload(read, &request, since);
    assert!(payload.entries.is_empty());
    assert_eq!(payload.coverage_start, Some(clock.now()));
    assert_eq!(codes(&payload), ["ios_device_log_backfill_partial"]);
}
