use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use trail_android::command::AndroidCommand;
use trail_android::{AndroidLogFollowing, AndroidLogLineSource, AndroidLogSourceClosing, AndroidLogSourceEvent};
use trail_base::{Buffering, TrailErrorCode, TrailResult, event_stream, throwing_event_stream};
use trail_diagnostics::{
    LogBackfillLimits, LogBackfillRequest, LogBackfillScope, LogEntry, LogFollowDrop, LogFollowDropReason,
    LogFollowLimits, LogFollowProviderEvent, LogFollowRequest, LogSeverity, LogsToolProvider,
};
use trail_tools::ToolCapabilityStatus;

use super::support::{BOOT, FakeAdb, OTHER_BOOT, Session, exit, on_device, output, provider, provider_without_sdk};
use crate::AndroidEmulatorToolsProvider;
use crate::logs::AndroidLogProviderEmitter;

fn clock_arguments() -> Vec<String> {
    on_device(&["shell", "date", "+%s.%3N"])
}

fn backfill_arguments(cutoff: &str) -> Vec<String> {
    on_device(&["logcat", "-d", "-v", "threadtime", "-t", cutoff])
}

fn pid_arguments(app: &str) -> Vec<String> {
    on_device(&["shell", "pidof", app])
}

fn adb_at_clock() -> Arc<FakeAdb> {
    let adb = FakeAdb::new();
    adb.script(clock_arguments(), [output("1000.500\n")]);
    adb
}

fn backfill(application_id: Option<&str>, limit: i64, lookback: i64) -> LogBackfillRequest {
    let scope = if application_id.is_some() { LogBackfillScope::Application } else { LogBackfillScope::Device };
    LogBackfillRequest::new(scope, application_id.map(str::to_owned), limit, lookback, None).unwrap()
}

fn follow(application_id: Option<&str>) -> LogFollowRequest {
    let scope = if application_id.is_some() { LogBackfillScope::Application } else { LogBackfillScope::Device };
    LogFollowRequest::new(scope, application_id.map(str::to_owned), None).unwrap()
}

#[tokio::test]
async fn device_backfill_reads_bounded_threadtime_logcat() {
    let adb = adb_at_clock();
    adb.script(
        backfill_arguments("993.500"),
        [output("01-02 03:04:05.678  123  456 I App: hello\n01-02 03:04:05.679  123  456 E App: failed\n")],
    );
    let session = Session::open().await;

    let payload = provider(adb.clone()).read_log_backfill(&backfill(None, 2, 7), &session.context()).await.unwrap();

    let messages: Vec<&str> = payload.entries.iter().map(|entry| entry.message.as_str()).collect();
    assert_eq!(messages, ["hello", "failed"]);
    assert_eq!(payload.entries[0].severity, LogSeverity::Info);
    assert_eq!(payload.entries[1].severity, LogSeverity::Error);
    assert!(!payload.truncated);
    let command = adb.commands().into_iter().find(|c| c.arguments == backfill_arguments("993.500")).unwrap();
    assert_eq!(command.executable.to_str(), Some("/test/adb"));
    assert_eq!(command.output_limit_bytes, LogBackfillLimits::MAXIMUM_AGGREGATE_RAW_BYTES);
    assert_eq!(adb.count(&clock_arguments()), 1);
}

#[tokio::test]
async fn application_backfill_resolves_a_pid_and_never_widens_the_scope() {
    let app = "com.example_app.release";
    let logcat = on_device(&["logcat", "-d", "-v", "threadtime", "--pid=4321", "-t", "970.500"]);
    let adb = adb_at_clock();
    adb.script(pid_arguments(app), [output("4321 9999\n")]);
    adb.script(logcat.clone(), [output("01-02 03:04:05.678  4321  7 D App: scoped\n")]);
    let session = Session::open().await;

    let payload =
        provider(adb.clone()).read_log_backfill(&backfill(Some(app), 500, 30), &session.context()).await.unwrap();

    assert_eq!(payload.entries[0].message, "scoped");
    let domain: Vec<_> = adb
        .arguments()
        .into_iter()
        .filter(|ran| [pid_arguments(app), clock_arguments(), logcat.clone()].contains(ran))
        .collect();
    assert_eq!(domain, [pid_arguments(app), clock_arguments(), logcat]);
}

#[tokio::test]
async fn a_boot_swap_after_logcat_prevents_publishing_the_backfill() {
    let adb = adb_at_clock();
    adb.script(backfill_arguments("970.500"), [output("01-02 03:04:05.678  123  7 I App: stale\n")]);
    adb.boot_identities(&[BOOT, OTHER_BOOT]);
    let session = Session::open().await;
    let provider = provider(adb.clone());

    let error = provider.read_log_backfill(&backfill(None, 500, 30), &session.context()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::DeviceChanged);
    assert!(error.retryable);
    assert_eq!(error.detail_value("actualBootIdentity"), Some(OTHER_BOOT));
    assert_eq!(adb.count(&backfill_arguments("970.500")), 1);
}

#[tokio::test]
async fn a_stopped_application_is_typed_absence_for_backfill_and_follow() {
    let app = "com.example.Stopped";
    let adb = FakeAdb::new();
    adb.script(pid_arguments(app), [exit(1, "", "")]);
    let session = Session::open().await;
    let provider = provider(adb.clone());

    let read = provider.read_log_backfill(&backfill(Some(app), 500, 30), &session.context()).await;
    let followed = provider.follow_logs(&follow(Some(app)), &session.context()).await;

    for error in [read.unwrap_err(), followed.err().unwrap()] {
        assert_eq!(error.code, TrailErrorCode::ApplicationNotRunning);
        assert!(error.retryable);
        assert_eq!(error.detail_value("applicationId"), Some(app));
    }
    assert!(!adb.arguments().iter().any(|arguments| arguments.contains(&"logcat".to_owned())));
}

#[tokio::test]
async fn a_native_failure_is_typed_and_exposes_no_output() {
    let adb = adb_at_clock();
    adb.script(backfill_arguments("970.500"), [exit(1, "must-not-escape", "private /Users/dev")]);
    let session = Session::open().await;

    let error = provider(adb).read_log_backfill(&backfill(None, 500, 30), &session.context()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
    assert!(error.retryable);
    assert!(!error.message.contains("private"));
    assert!(!error.details.iter().any(|detail| detail.value.contains("/Users/dev")));
}

#[tokio::test]
async fn an_unsupported_guest_clock_is_unavailable_without_a_pretended_window() {
    let adb = FakeAdb::new();
    adb.script(clock_arguments(), [output("unsupported\n")]);
    let session = Session::open().await;

    let error =
        provider(adb.clone()).read_log_backfill(&backfill(None, 500, 30), &session.context()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert!(!error.retryable);
    assert_eq!(error.detail_value("lookbackSeconds"), Some("30"));
    assert!(!adb.arguments().iter().any(|arguments| arguments.contains(&"logcat".to_owned())));
}

#[test]
fn observability_is_advertised_only_with_resolved_adb() {
    let catalog = provider_without_sdk().observability_capabilities();

    assert_eq!(catalog.len(), 2);
    for capability in catalog {
        assert_eq!(capability.status, ToolCapabilityStatus::Unavailable);
        assert!(capability.diagnostic.is_some());
        assert!(capability.operations.iter().all(|operation| operation.diagnostic.is_some()));
    }
}

/// A follow whose source says what a test gives it, then ends (or stays open).
#[derive(Default)]
struct FakeFollower {
    lines: Vec<String>,
    stays_open: bool,
    opened: Mutex<Vec<AndroidCommand>>,
    closes: Arc<Closes>,
}

#[derive(Default)]
struct Closes {
    count: Mutex<usize>,
    finish: Mutex<Option<Box<dyn Fn() + Send>>>,
}

#[async_trait]
impl AndroidLogSourceClosing for Closes {
    async fn close(&self) {
        if let Some(finish) = self.finish.lock().unwrap().take() {
            *self.count.lock().unwrap() += 1;
            finish();
        }
    }
}

#[async_trait]
impl AndroidLogFollowing for FakeFollower {
    async fn open(
        &self,
        command: AndroidCommand,
        _maximum_line_bytes: usize,
        _buffer_capacity: usize,
    ) -> TrailResult<AndroidLogLineSource> {
        self.opened.lock().unwrap().push(command);
        let (sender, events) = throwing_event_stream(Buffering::Unbounded);
        for line in &self.lines {
            sender.send(AndroidLogSourceEvent::Line(line.clone()));
        }
        if !self.stays_open {
            sender.finish();
        }
        *self.closes.finish.lock().unwrap() = Some(Box::new(move || sender.finish()));
        Ok(AndroidLogLineSource::new(events, self.closes.clone()))
    }
}

fn following(adb: Arc<FakeAdb>, follower: Arc<FakeFollower>) -> AndroidEmulatorToolsProvider {
    let mut provider = provider(adb);
    provider.log_follower = follower;
    provider
}

fn one_line() -> Arc<FakeFollower> {
    Arc::new(FakeFollower {
        lines: vec!["01-02 03:04:05.678  4321  7 D App: followed".to_owned()],
        ..Default::default()
    })
}

/// The entries of a follow up to its end.
async fn drain(provider: &AndroidEmulatorToolsProvider, request: &LogFollowRequest) -> Vec<String> {
    let session = Session::open().await;
    let mut subscription = provider.follow_logs(request, &session.context()).await.unwrap();
    let mut messages = Vec::new();
    while let Some(event) = subscription.events.next().await {
        match event.unwrap() {
            LogFollowProviderEvent::Entry(entry) => messages.push(entry.message),
            LogFollowProviderEvent::Dropped(drop) => panic!("dropped: {drop:?}"),
        }
    }
    subscription.close().await;
    messages
}

#[tokio::test]
async fn a_finite_source_is_mapped_and_ends_cleanly() {
    let follower = one_line();

    let messages = drain(&following(FakeAdb::new(), follower.clone()), &follow(None)).await;

    assert_eq!(messages, ["followed"]);
    let opened = follower.opened.lock().unwrap();
    assert_eq!(opened[0].arguments, on_device(&["logcat", "-v", "threadtime", "-T", "1"]));
}

#[tokio::test]
async fn an_application_follow_is_scoped_by_uid_or_else_by_pid() {
    let app = "com.example.follow";
    for (sdk, expected) in [("34\n", "--uid=10123"), ("30\n", "--pid=4321")] {
        let adb = FakeAdb::new();
        adb.script(pid_arguments(app), [output("4321 9999\n")]);
        adb.script(on_device(&["shell", "getprop", "ro.build.version.sdk"]), [output(sdk)]);
        adb.script(on_device(&["shell", "stat", "-c", "%u", "/proc/4321"]), [output("10123\n")]);
        let follower = one_line();

        drain(&following(adb, follower.clone()), &follow(Some(app))).await;

        let opened = follower.opened.lock().unwrap();
        assert_eq!(opened[0].arguments, on_device(&["logcat", "-v", "threadtime", "-T", "1", expected]));
    }
}

#[tokio::test]
async fn closing_a_live_follow_closes_its_source_once() {
    let follower = Arc::new(FakeFollower {
        lines: vec!["01-02 03:04:05.678  1  1 I App: live".to_owned()],
        stays_open: true,
        ..Default::default()
    });
    let session = Session::open().await;
    let mut subscription =
        following(FakeAdb::new(), follower.clone()).follow_logs(&follow(None), &session.context()).await.unwrap();
    assert!(subscription.events.next().await.is_some());

    tokio::join!(subscription.close(), subscription.close());

    assert_eq!(*follower.closes.count.lock().unwrap(), 1);
}

#[tokio::test]
async fn a_dropped_aggregate_keeps_its_full_line_count_across_the_provider_buffer() {
    let entry = |message: &str| LogFollowProviderEvent::Entry(LogEntry::new(message, LogSeverity::Info, message));
    let dropped = |count| {
        LogFollowProviderEvent::Dropped(LogFollowDrop::new(count, LogFollowDropReason::BufferOverflow).unwrap())
    };
    let (sender, mut events) = event_stream(Buffering::Oldest(1));
    let mut emitter = AndroidLogProviderEmitter::new(sender);

    emitter.emit(entry("first"));
    emitter.emit(dropped(7));
    assert_eq!(events.next().await, Some(Ok(entry("first"))));

    emitter.emit(entry("second"));
    assert_eq!(events.next().await, Some(Ok(dropped(7))));

    emitter.finish(None);
    assert_eq!(events.next().await, Some(Ok(dropped(1))));
    assert_eq!(events.next().await, None);
}

/// A reader that never kept up gets the oldest lines in order, then an error in place of the count
/// that found no room.
#[tokio::test]
async fn an_overflow_the_reader_missed_is_never_silent() {
    let limit = LogFollowLimits::MAXIMUM_BUFFERED_EVENTS;
    let lines = (0..limit + 8).map(|line| format!("01-02 03:04:05.678  1  1 I App: line {line}")).collect();
    let follower = Arc::new(FakeFollower { lines, ..Default::default() });
    let session = Session::open().await;
    let mut subscription =
        following(FakeAdb::new(), follower).follow_logs(&follow(None), &session.context()).await.unwrap();

    let mut events = Vec::new();
    while let Some(event) = subscription.events.next().await {
        events.push(event);
    }

    let failure = events.pop().unwrap().unwrap_err();
    assert_eq!(failure.code, TrailErrorCode::HostTransportUnavailable);
    assert_eq!(failure.message, "The Android log follow buffer overflow could not be delivered.");
    assert!(failure.retryable);
    let messages: Vec<String> = events
        .into_iter()
        .map(|event| match event {
            Ok(LogFollowProviderEvent::Entry(entry)) => entry.message,
            other => panic!("not an entry: {other:?}"),
        })
        .collect();
    assert_eq!(messages, (0..limit).map(|line| format!("line {line}")).collect::<Vec<_>>());
}

#[tokio::test]
async fn a_boot_swap_ends_a_follow_with_device_changed_and_closes_its_source() {
    let adb = FakeAdb::new();
    adb.boot_identities(&[BOOT, OTHER_BOOT]);
    let follower = Arc::new(FakeFollower { stays_open: true, ..Default::default() });
    let session = Session::open().await;
    let mut subscription =
        following(adb, follower.clone()).follow_logs(&follow(None), &session.context()).await.unwrap();

    let error = subscription.events.next().await.unwrap().unwrap_err();

    assert_eq!(error.code, TrailErrorCode::DeviceChanged);
    assert!(error.retryable);
    assert_eq!(error.detail_value("actualBootIdentity"), Some(OTHER_BOOT));
    // The source is closed before the error reaches the consumer.
    assert_eq!(*follower.closes.count.lock().unwrap(), 1);
    subscription.close().await;
    assert_eq!(*follower.closes.count.lock().unwrap(), 1);
}

#[tokio::test]
async fn the_follow_boot_fence_reads_the_instance_again_only_on_a_device_list_change() {
    let boot_read = on_device(&["shell", "cat", "/proc/sys/kernel/random/boot_id"]);
    let adb = FakeAdb::new();
    // The resolver read for the instance, the fence's first confirmation, then the swap.
    adb.boot_identities(&[BOOT, BOOT, OTHER_BOOT]);
    let follower = Arc::new(FakeFollower { stays_open: true, ..Default::default() });
    let (changed, changes) = event_stream::<()>(Buffering::Unbounded);
    let changes = Mutex::new(Some(changes));
    let mut provider = following(adb.clone(), follower);
    provider.device_changes = Arc::new(move || changes.lock().unwrap().take().unwrap());
    let session = Session::open().await;
    let mut subscription = provider.follow_logs(&follow(None), &session.context()).await.unwrap();

    while adb.count(&boot_read) < 2 {
        tokio::task::yield_now().await;
    }
    assert!(subscription.events.try_next().is_none());
    assert_eq!(adb.count(&boot_read), 2);

    changed.send(());
    let error = subscription.events.next().await.unwrap().unwrap_err();

    assert_eq!(error.code, TrailErrorCode::DeviceChanged);
    subscription.close().await;
}
