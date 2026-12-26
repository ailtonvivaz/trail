use std::time::Duration;

use super::*;
use crate::protocol::AndroidRunnerScreenReaderEntry;

fn at(milliseconds: u64) -> SystemTime {
    UNIX_EPOCH + Duration::from_millis(milliseconds)
}

struct Journal {
    now: i64,
    start: i64,
    playback: Option<i64>,
    end: Option<i64>,
    mark: u64,
    kind: &'static str,
}

impl Default for Journal {
    fn default() -> Self {
        Self { now: 500, start: 200, playback: None, end: None, mark: 1, kind: "utterance" }
    }
}

impl Journal {
    fn batch(self) -> AndroidRunnerJournalBatch {
        AndroidRunnerJournalBatch {
            runner_instance_id: "runner-1".into(),
            elapsed_realtime_ms: self.now,
            entries: vec![AndroidRunnerScreenReaderEntry {
                mark: self.mark,
                kind: self.kind.into(),
                text: "Save".into(),
                time_ms: self.start,
                group: None,
                priority: None,
                package_name: None,
                interrupted: self.end.map(|_| false),
                start_time_ms: self.playback,
                end_time_ms: self.end,
            }],
            next: self.mark,
            focus: None,
        }
    }
}

#[test]
fn entries_use_the_host_clock_and_keep_their_start() {
    let mut timebase = AndroidRunnerJournalTimebase::default();
    let first = Journal { now: 5_000, start: 4_900, ..Journal::default() };
    let first = timebase.map(first.batch(), at(1_700_000_000_000)).expect("mapped");
    let update = Journal { now: 5_400, start: 4_900, playback: Some(5_010), end: Some(5_200), ..Journal::default() };
    let update = timebase.map(update.batch(), at(1_700_000_000_420)).expect("mapped");
    assert_eq!(first.entries[0].time_ms, 1_699_999_999_900);
    assert_eq!((first.entries[0].start_time_ms, first.entries[0].end_time_ms), (None, None));
    assert_eq!(update.entries[0].time_ms, first.entries[0].time_ms);
    assert_eq!(update.entries[0].start_time_ms, Some(1_700_000_000_010));
    assert_eq!(update.entries[0].end_time_ms, Some(1_700_000_000_200));
}

#[test]
fn an_announcement_after_a_clock_change_uses_a_fresh_host_sample() {
    let mut timebase = AndroidRunnerJournalTimebase::default();
    timebase.map(Journal::default().batch(), at(1_700_000_000_000)).expect("mapped");
    let later = Journal { now: 1_000, start: 1_000, mark: 2, kind: "announcement", ..Journal::default() };
    let result = timebase.map(later.batch(), at(1_700_000_002_000)).expect("mapped");
    assert_eq!(result.entries[0].time_ms, 1_700_000_002_000);
}

fn refused(journal: Journal) -> bool {
    let mut timebase = AndroidRunnerJournalTimebase::default();
    timebase.map(journal.batch(), at(1_700_000_000_000)) == Err(AndroidRunnerPrivateProtocolError::MalformedFrame)
}

#[test]
fn invalid_runner_clock_readings_are_refused_before_conversion() {
    let cases =
        [(i64::MIN, 0, 0), (i64::MAX, 0, 0), (500, -1, 0), (500, 501, 501), (500, 200, 199), (500, 200, i64::MAX)];
    for (now, start, end) in cases {
        assert!(refused(Journal { now, start, end: Some(end), ..Journal::default() }), "{now} {start} {end}");
    }
}

#[test]
fn playback_fits_between_the_request_and_the_end() {
    for playback in [i64::MIN, 199, 401, i64::MAX] {
        let journal = Journal { playback: Some(playback), end: Some(400), ..Journal::default() };
        assert!(refused(journal), "{playback}");
    }
}
