//! What a release build writes, unless a test says otherwise: a test build reveals by default.

use std::fs;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use trail_base::{DeviceId, TrailError, TrailErrorCode};
use trail_logging::*;

/// Destinations are process-wide and tests run side by side, so a recorder is added, never installed
/// over the others, and only keeps the lines of its own category.
struct Recorder {
    category: String,
    lines: Mutex<Vec<String>>,
}

impl Recorder {
    fn new(logger: Logger, minimum: LogLevel) -> Arc<Self> {
        let recorder = Arc::new(Self { category: logger.category(), lines: Mutex::default() });
        add_destination(LogDestination::new(recorder.clone(), minimum));
        recorder
    }

    fn messages(&self) -> Vec<String> {
        self.lines.lock().unwrap().clone()
    }
}

impl LogSink for Recorder {
    fn write(&self, entry: &LogEntry) {
        if entry.category == self.category {
            self.lines.lock().unwrap().push(entry.message.clone());
        }
    }
}

fn entry(message: &str) -> LogEntry {
    LogEntry {
        date: SystemTime::now(),
        level: LogLevel::Debug,
        category: "daemon.test".into(),
        message: message.into(),
    }
}

fn is_hash(text: &str, prefix: &str) -> bool {
    text.strip_prefix(prefix)
        .and_then(|rest| rest.strip_prefix("<hash:"))
        .and_then(|rest| rest.strip_suffix('>'))
        .is_some_and(|digest| digest.len() == 8 && digest.bytes().all(|byte| byte.is_ascii_hexdigit()))
}

#[test]
fn a_category_is_the_area_then_the_topic() {
    assert_eq!(Logger::new(Area::Daemon, "bootstrap").category(), "daemon.bootstrap");
    assert_eq!(Logger::new(Area::Cli, "").category(), "cli");
}

#[test]
fn a_value_is_private_unless_its_type_proves_it_is_trails() {
    with_reveals(false, || {
        assert_eq!(LogValue::private("hunter2").as_str(), "<private>");
        assert_eq!(LogValue::private(1234).as_str(), "<private>");
        assert_eq!(LogValue::public(3).as_str(), "3");
        assert_eq!(LogValue::public(0.5).as_str(), "0.5");
        assert_eq!(LogValue::public(3.0).as_str(), "3.0");
        assert_eq!(LogValue::public(true).as_str(), "true");
        assert_eq!(LogValue::public(TrailErrorCode::Timeout).as_str(), "timeout");
        assert_eq!(LogValue::public(None::<i32>).as_str(), "nil");
        assert_eq!(LogValue::public(vec![1, 2]).as_str(), "[1,2]");
        assert_eq!(LogValue::version("26B118").as_str(), "26B118");
        assert_eq!(LogValue::version("Ada's build").as_str(), "<not-a-version>");
    });
}

#[test]
fn an_id_keeps_trails_shapes_and_hashes_anything_a_user_named() {
    with_reveals(false, || {
        let simulator = "ios-simulator:11111111-2222-3333-4444-555555555555";
        assert_eq!(LogValue::id(simulator).as_str(), simulator);
        let correlation = "corr-11111111-2222-3333-4444-555555555555";
        assert_eq!(LogValue::id(correlation).as_str(), correlation);
        assert_eq!(LogValue::id("01J4A5P9X4QJXG2FQ9Q6G7V0P3").as_str(), "01J4A5P9X4QJXG2FQ9Q6G7V0P3");
        assert!(is_hash(LogValue::id("android-emulator:My_Pixel").as_str(), "android-emulator:"));
        assert!(is_hash(LogValue::id("My Pixel").as_str(), ""));
        assert!(is_hash(LogValue::hash("com.example.app").as_str(), ""));
        assert_eq!(LogValue::optional_id(None::<&str>).as_str(), "nil");
        let device = DeviceId::parse("android-emulator:My_Pixel").unwrap();
        assert!(is_hash(LogValue::public(device).as_str(), "android-emulator:"));
    });
}

#[derive(Debug)]
struct Failure {
    #[allow(dead_code, reason = "read through Debug")]
    path: String,
}

impl std::fmt::Display for Failure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "could not read {}", self.path)
    }
}

impl std::error::Error for Failure {}

#[test]
fn an_error_never_writes_what_it_carries_in_a_release_build() {
    let failure = Failure { path: "/Users/dev/Projects/Secret/app".into() };
    let trail =
        TrailError::new(TrailErrorCode::Timeout, "Ada's app did not answer").detail("applicationId", "com.example.app");
    let missing = fs::read("/nonexistent/Secret").unwrap_err();
    with_reveals(false, || {
        let text = LogValue::error(&failure).as_str().to_owned();
        assert!(text.ends_with("Failure") && !text.contains("Secret"), "{text}");
        assert_eq!(LogValue::error(&trail).as_str(), "trail_base::error::TrailError[timeout]");
        assert!(LogValue::error(&missing).as_str().starts_with("std::io::error::Error[NotFound"));
    });
    with_reveals(true, || assert!(LogValue::error(&failure).as_str().contains("/Users/dev/Projects/Secret/app")));
}

#[test]
fn a_development_build_reveals_what_a_release_build_hides() {
    with_reveals(true, || {
        assert_eq!(LogValue::private("hunter2").as_str(), "hunter2");
        assert_eq!(LogValue::hash("com.example.app").as_str(), "com.example.app");
        assert_eq!(LogValue::id("My Pixel").as_str(), "My Pixel");
    });
}

#[test]
fn fields_follow_the_message_quoted_when_they_need_it() {
    static LOG: Logger = Logger::new(Area::Diagnostics, "fields");
    let recorder = Recorder::new(LOG, LogLevel::Debug);
    with_reveals(false, || {
        LOG.error(
            "Capture failed",
            &[
                ("device", LogValue::public("A1")),
                ("reason", LogValue::public("no space left")),
                ("text", LogValue::private("hunter2")),
                ("empty", LogValue::public("")),
                ("stderr", LogValue::public("line1\r\nsays \"no\"\\")),
            ],
        );
    });
    assert_eq!(
        recorder.messages(),
        [r#"Capture failed device=A1 reason="no space left" text=<private> empty="" stderr="line1\r\nsays \"no\"\\""#]
    );
}

#[test]
fn each_destination_takes_the_levels_from_its_own_minimum() {
    static LOG: Logger = Logger::new(Area::Diagnostics, "destinations");
    let everything = Recorder::new(LOG, LogLevel::Debug);
    let important = Recorder::new(LOG, LogLevel::Warning);
    LOG.debug("step", &[]);
    LOG.error("failed", &[]);
    assert_eq!(everything.messages(), ["step", "failed"]);
    assert_eq!(important.messages(), ["failed"]);
}

#[test]
fn the_timestamp_is_iso_8601_in_utc_with_milliseconds() {
    let at = |milliseconds: u64| timestamp(UNIX_EPOCH + Duration::from_millis(milliseconds));
    assert_eq!(at(0), "1970-01-01T00:00:00.000Z");
    assert_eq!(at(1_795_178_096_789), "2026-11-20T12:34:56.789Z");
    // A leap day, and the last millisecond of a year.
    assert_eq!(at(1_709_164_800_000), "2024-02-29T00:00:00.000Z");
    assert_eq!(at(1_735_689_599_999), "2024-12-31T23:59:59.999Z");
    assert_eq!(timestamp(UNIX_EPOCH - Duration::from_millis(1)), "1969-12-31T23:59:59.999Z");
}

#[test]
fn a_line_names_its_time_level_process_and_category_and_keeps_a_multi_line_message() {
    let entry = LogEntry {
        date: UNIX_EPOCH,
        level: LogLevel::Notice,
        category: "runtime.session".into(),
        message: "Session retiring\nreason=closed".into(),
    };
    let line = format_line(&entry, "daemon", 42);
    assert_eq!(
        line,
        "1970-01-01T00:00:00.000Z notice  daemon[42] runtime.session: Session retiring\n\treason=closed\n"
    );
    let levels: Vec<_> = line.lines().map(level_of_line).collect();
    assert_eq!(levels, [Some(LogLevel::Notice), None]);
}

fn sink(folder: &Path, process: &str, maximum: u64) -> FileLogSink {
    FileLogSink::new(&folder.join("logs"), process, false, maximum)
}

#[test]
fn the_file_keeps_every_line_it_is_given() {
    let folder = tempfile::tempdir().unwrap();
    let sink = sink(folder.path(), "daemon", FileLogSink::DEFAULT_MAXIMUM_BYTES);
    sink.write(&entry("first"));
    sink.write(&entry("second"));
    let text = fs::read_to_string(sink.path()).unwrap();
    assert!(sink.path().ends_with("logs/daemon.log"));
    assert_eq!(text.lines().count(), 2);
    assert!(text.contains("daemon.test: first"));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(fs::metadata(sink.path()).unwrap().permissions().mode() & 0o777, 0o600);
    }
}

#[test]
fn past_the_limit_the_file_rotates_and_never_keeps_more_than_two() {
    let folder = tempfile::tempdir().unwrap();
    let sink = sink(folder.path(), "daemon", 2_000);
    for index in 0..400 {
        sink.write(&entry(&format!("line {index}")));
    }
    let mut names: Vec<String> = fs::read_dir(folder.path().join("logs"))
        .unwrap()
        .map(|file| file.unwrap().file_name().into_string().unwrap())
        .filter(|name| !name.ends_with(".lock"))
        .collect();
    names.sort();
    assert_eq!(names, ["daemon.log", "daemon.log.1"]);
    assert!(fs::metadata(sink.path()).unwrap().len() <= 2_000);
    assert!(fs::metadata(sink.rotated_path()).unwrap().len() <= 2_000);
    assert!(fs::read_to_string(sink.path()).unwrap().contains("line 399"));
}

#[test]
fn two_writers_of_the_same_file_lose_no_line_and_tear_none() {
    let folder = tempfile::tempdir().unwrap();
    let sinks = [sink(folder.path(), "cli", u64::MAX), sink(folder.path(), "cli", u64::MAX)];
    std::thread::scope(|scope| {
        for (name, sink) in ["a", "b"].into_iter().zip(&sinks) {
            scope.spawn(move || (0..500).for_each(|index| sink.write(&entry(&format!("{name} {index}")))));
        }
    });
    let text = fs::read_to_string(sinks[0].path()).unwrap();
    assert_eq!(text.lines().count(), 1_000);
    assert!(text.lines().all(|line| level_of_line(line) == Some(LogLevel::Debug)));
}

#[test]
fn a_writer_follows_the_file_after_another_one_rotated_it() {
    let folder = tempfile::tempdir().unwrap();
    let stale = sink(folder.path(), "cli", 1_000);
    stale.write(&entry("before"));
    let other = sink(folder.path(), "cli", 1_000);
    (0..30).for_each(|index| other.write(&entry(&format!("filler {index}"))));
    (0..30).for_each(|index| stale.write(&entry(&format!("after {index}"))));
    assert!(fs::read_to_string(stale.path()).unwrap().contains("after 29"));
    assert!(fs::metadata(stale.path()).unwrap().len() <= 1_000);
}

#[test]
fn a_revealing_process_writes_its_own_file_a_release_archive_can_tell_by_name() {
    let folder = tempfile::tempdir().unwrap();
    let revealing = FileLogSink::new(folder.path(), "daemon", true, FileLogSink::DEFAULT_MAXIMUM_BYTES);
    revealing.write(&entry("revealed"));
    assert!(revealing.path().ends_with("daemon.dev.log"));
    assert!(revealing.rotated_path().ends_with("daemon.dev.log.1"));
    for (name, expected) in
        [("daemon.dev.log", true), ("cli.dev.log.1", true), ("daemon.log", false), ("daemon.log.1", false)]
    {
        assert_eq!(is_revealing_file_name(name), expected, "{name}");
    }
    // The line still names its process, not the file.
    assert!(fs::read_to_string(revealing.path()).unwrap().contains(" daemon["));
}

#[test]
fn a_file_that_cannot_be_opened_drops_the_line() {
    let folder = tempfile::tempdir().unwrap();
    // The folder of the log is a file: it can never be created.
    fs::write(folder.path().join("logs"), b"").unwrap();
    let sink = sink(folder.path(), "daemon", FileLogSink::DEFAULT_MAXIMUM_BYTES);
    sink.write(&entry("lost"));
    sink.write(&entry("lost again"));
    assert!(!sink.path().exists());
}
