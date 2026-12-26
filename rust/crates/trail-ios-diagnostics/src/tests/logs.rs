use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use tokio::sync::Notify;
use trail_base::{Buffering, TrailError, TrailErrorCode, TrailErrorDetail, TrailResult, event_stream};
use trail_diagnostics::{
    LogBackfillLimits, LogBackfillRequest, LogBackfillScope, LogFollowDrop, LogFollowDropReason,
    LogFollowProviderEvent, LogFollowRequest, LogSeverity, LogsToolProvider, Subscription,
};
use trail_ios_toolchain::SimulatorCommand;

use super::support::{Outcome, ScriptedExecutor, Session, UDID, command, exited, output, provider};
use crate::{
    IosSimulatorLogFollowing, IosSimulatorLogSourceEvent, IosSimulatorToolsPolicy, LogFollowSourceDropReason,
    SubprocessIosSimulatorLogFollower, application_process_id,
};

const AGGREGATE: usize = LogBackfillLimits::MAXIMUM_AGGREGATE_RAW_BYTES;

#[derive(Default)]
struct ScriptedFollower {
    events: Vec<IosSimulatorLogSourceEvent>,
    commands: Mutex<Vec<SimulatorCommand>>,
    closes: Arc<AtomicUsize>,
}

impl ScriptedFollower {
    fn new(events: Vec<IosSimulatorLogSourceEvent>) -> Arc<Self> {
        Arc::new(Self { events, ..Self::default() })
    }

    fn commands(&self) -> Vec<SimulatorCommand> {
        self.commands.lock().unwrap().clone()
    }

    fn close_count(&self) -> usize {
        self.closes.load(Ordering::SeqCst)
    }
}

#[async_trait]
impl IosSimulatorLogFollowing for ScriptedFollower {
    async fn open(
        &self,
        command: SimulatorCommand,
        _maximum_line_bytes: usize,
        _buffer_capacity: usize,
    ) -> TrailResult<Subscription<IosSimulatorLogSourceEvent>> {
        self.commands.lock().unwrap().push(command);
        let (sender, events) = event_stream(Buffering::Unbounded);
        for event in &self.events {
            sender.send(Ok(event.clone()));
        }
        sender.finish();
        let closes = self.closes.clone();
        Ok(Subscription::new(events, move || {
            closes.fetch_add(1, Ordering::SeqCst);
            std::future::ready(())
        }))
    }
}

fn line(text: &str) -> IosSimulatorLogSourceEvent {
    IosSimulatorLogSourceEvent::Line(text.to_owned())
}

fn application_request() -> LogFollowRequest {
    LogFollowRequest::new(LogBackfillScope::Application, Some("com.example.Sample".to_owned()), None).unwrap()
}

fn launchctl_list() -> SimulatorCommand {
    command(&["simctl", "spawn", UDID, "launchctl", "list"], 4 * 1_024 * 1_024)
}

fn device_request(limit: i64, lookback: i64) -> LogBackfillRequest {
    LogBackfillRequest::new(LogBackfillScope::Device, None, limit, lookback, None).unwrap()
}

async fn follow_all(
    provider: &crate::IosSimulatorDiagnosticsProvider,
    request: &LogFollowRequest,
    session: &Session,
) -> Vec<LogFollowProviderEvent> {
    let mut subscription = provider.follow_logs(request, &session.context()).await.unwrap();
    let mut received = Vec::new();
    while let Some(event) = subscription.events.next().await {
        received.push(event.unwrap());
    }
    subscription.close().await;
    received
}

#[tokio::test]
async fn device_backfill_uses_the_bounded_ndjson_command() {
    let executor = ScriptedExecutor::new([output(
        "{\"messageType\":\"Info\",\"eventMessage\":\"one\"}\n{\"messageType\":\"Error\",\"eventMessage\":\"two\"}\n{\"count\":2,\"finished\":1}\n",
    )]);
    let session = Session::open().await;
    let payload =
        provider(executor.clone()).read_log_backfill(&device_request(2, 7), &session.context()).await.unwrap();

    assert_eq!(payload.entries.iter().map(|entry| entry.message.as_str()).collect::<Vec<_>>(), ["one", "two"]);
    assert_eq!(
        payload.entries.iter().map(|entry| entry.severity).collect::<Vec<_>>(),
        [LogSeverity::Info, LogSeverity::Error]
    );
    assert!(!payload.truncated);
    assert_eq!(payload.dropped_line_count, 0);
    assert_eq!(
        executor.commands(),
        [command(
            &["simctl", "spawn", UDID, "log", "show", "--style", "ndjson", "--last", "7s", "--info", "--debug"],
            AGGREGATE
        )]
    );
}

#[tokio::test]
async fn application_backfill_resolves_the_exact_pid_before_the_predicate() {
    let executor = ScriptedExecutor::new([
        output(
            "0\t0\tUIKitApplication:com.example.zero[dead]\n812\t0\tUIKitApplication:com.example.Sample[abcd][rb-legacy]\n813\t0\tUIKitApplication:com.example.SampleExtra[abcd][rb-legacy]\n",
        ),
        output("{\"messageType\":\"Default\",\"eventMessage\":\"scoped\",\"processID\":812}\n"),
    ]);
    let request =
        LogBackfillRequest::new(LogBackfillScope::Application, Some("com.example.Sample".to_owned()), 10, 11, None)
            .unwrap();
    let session = Session::open().await;
    let payload = provider(executor.clone()).read_log_backfill(&request, &session.context()).await.unwrap();

    assert_eq!(payload.entries.iter().map(|entry| entry.message.as_str()).collect::<Vec<_>>(), ["scoped"]);
    assert_eq!(payload.entries[0].process_id, Some(812));
    assert_eq!(
        executor.commands(),
        [
            launchctl_list(),
            command(
                &[
                    "simctl",
                    "spawn",
                    UDID,
                    "log",
                    "show",
                    "--style",
                    "ndjson",
                    "--last",
                    "11s",
                    "--info",
                    "--debug",
                    "--predicate",
                    "processID == 812"
                ],
                AGGREGATE
            ),
        ]
    );
}

#[tokio::test]
async fn a_tail_as_small_as_the_limit_keeps_the_entries_before_the_control_records() {
    let executor = ScriptedExecutor::new([output(
        "{\"eventMessage\":\"first\",\"messageType\":\"Info\"}\n{\"eventMessage\":\"second\",\"messageType\":\"Info\"}\n{\"processImagePath\":\"/usr/bin/log\",\"subsystem\":\"com.apple.log\",\"eventMessage\":\"log run noninteractively with args: 'log' 'show' --style ndjson\"}\n{\"count\":2,\"finished\":1}\n",
    )]);
    let policy = IosSimulatorToolsPolicy { raw_log_tail_capacity: 2, ..IosSimulatorToolsPolicy::default() };
    let session = Session::open().await;
    let payload = provider(executor)
        .with_policy(policy)
        .read_log_backfill(&device_request(2, 5), &session.context())
        .await
        .unwrap();

    assert_eq!(payload.entries.iter().map(|entry| entry.message.as_str()).collect::<Vec<_>>(), ["first", "second"]);
    assert!(!payload.truncated);
    assert_eq!(payload.dropped_line_count, 0);
    assert!(payload.diagnostics.is_empty());
}

#[tokio::test]
async fn an_application_without_a_pid_never_widens_to_the_device() {
    let executor = ScriptedExecutor::new([output("123\t0\tUIKitApplication:com.example.Other[abcd]\n")]);
    let request =
        LogBackfillRequest::with_defaults(LogBackfillScope::Application, Some("com.example.Missing".to_owned()))
            .unwrap();
    let session = Session::open().await;
    let error = provider(executor.clone()).read_log_backfill(&request, &session.context()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::ApplicationNotRunning);
    assert!(error.retryable);
    assert_eq!(error.message, "The requested application is not running in the iOS Simulator.");
    assert!(error.details.contains(&TrailErrorDetail::new("applicationId", "com.example.Missing")));
    assert_eq!(executor.commands().len(), 1);
}

#[tokio::test]
async fn a_failed_log_command_returns_none_of_its_output() {
    let executor = ScriptedExecutor::new([exited(
        1,
        "{\"eventMessage\":\"must not escape\"}\n",
        "private simulator failure /Users/dev",
    )]);
    let session = Session::open().await;
    let request = LogBackfillRequest::with_defaults(LogBackfillScope::Device, None).unwrap();
    let error = provider(executor).read_log_backfill(&request, &session.context()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
    assert!(error.retryable);
    assert_eq!(error.message, "Could not read logs from the iOS Simulator.");
    assert!(!error.details.contains(&TrailErrorDetail::new("stderr", "private simulator failure /Users/dev")));
}

#[tokio::test]
async fn a_timeout_keeps_its_code_and_hides_the_host_failure() {
    let failure =
        TrailError::new(TrailErrorCode::Timeout, "subprocess secret failure /Users/dev").detail("stderr", "private");
    let executor = ScriptedExecutor::new([Outcome::Failure(failure)]);
    let session = Session::open().await;
    let request = LogBackfillRequest::with_defaults(LogBackfillScope::Device, None).unwrap();
    let error = provider(executor).read_log_backfill(&request, &session.context()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::Timeout);
    assert!(error.retryable);
    assert_eq!(error.message, "Reading iOS Simulator logs exceeded its deadline.");
    assert_eq!(error.details, [TrailErrorDetail::new("deviceId", format!("ios-simulator:{UDID}"))]);
}

#[tokio::test]
async fn dropping_a_backfill_cancels_the_host_read() {
    let started = Arc::new(Notify::new());
    let executor = ScriptedExecutor::new([Outcome::Suspend(started.clone())]);
    let session = Session::open().await;
    let provider = provider(executor);
    let request = LogBackfillRequest::with_defaults(LogBackfillScope::Device, None).unwrap();
    let context = session.context();
    tokio::select! {
        _ = provider.read_log_backfill(&request, &context) => panic!("the read cannot end"),
        () = started.notified() => {}
    }
}

#[test]
fn the_policy_has_bounded_defaults() {
    use std::time::Duration;
    let policy = IosSimulatorToolsPolicy::default();
    assert_eq!(policy.launchctl_timeout, Duration::from_secs(5));
    assert_eq!(policy.log_backfill_timeout, Duration::from_secs(10));
    assert_eq!(policy.standard_error_limit_bytes, 64 * 1_024);
    assert_eq!(policy.max_log_line_bytes, 256 * 1_024);
    assert_eq!(policy.raw_log_tail_capacity, 1_000);
    assert!(policy.raw_log_tail_capacity <= IosSimulatorToolsPolicy::MAXIMUM_RAW_LOG_TAIL_CAPACITY);
    assert_eq!(policy.hooks_command_timeout, Duration::from_secs(8));
}

#[tokio::test]
async fn log_follow_reports_parsed_and_dropped_events() {
    let follower = ScriptedFollower::new(vec![
        line("{\"messageType\":\"Info\",\"eventMessage\":\"live\",\"subsystem\":\"com.example.app\"}"),
        line("{not-json}"),
        IosSimulatorLogSourceEvent::Dropped { count: 3, reason: LogFollowSourceDropReason::BufferOverflow },
    ]);
    let session = Session::open().await;
    let provider = provider(ScriptedExecutor::new([])).with_log_follower(follower.clone());
    let request = LogFollowRequest::new(LogBackfillScope::Device, None, None).unwrap();
    let received = follow_all(&provider, &request, &session).await;

    assert_eq!(received.len(), 3);
    assert!(matches!(&received[0], LogFollowProviderEvent::Entry(entry) if entry.message == "live"));
    assert_eq!(
        received[1],
        LogFollowProviderEvent::Dropped(LogFollowDrop::new(1, LogFollowDropReason::MalformedSourceLine).unwrap())
    );
    assert_eq!(
        received[2],
        LogFollowProviderEvent::Dropped(LogFollowDrop::new(3, LogFollowDropReason::BufferOverflow).unwrap())
    );
    assert_eq!(
        follower.commands(),
        [command(&["simctl", "spawn", UDID, "log", "stream", "--style", "ndjson", "--level", "info"], AGGREGATE)]
    );
    assert_eq!(follower.close_count(), 1);
}

#[tokio::test]
async fn application_log_follow_follows_the_executable() {
    let root = tempfile::tempdir().unwrap();
    let bundle = root.path().join("Sample \"Q\".app");
    std::fs::create_dir(&bundle).unwrap();
    let mut info = plist::Dictionary::new();
    info.insert("CFBundleExecutable".to_owned(), "Sample".into());
    plist::Value::Dictionary(info).to_file_xml(bundle.join("Info.plist")).unwrap();
    let executor = ScriptedExecutor::new([
        output("441\t0\tUIKitApplication:com.example.Sample[abcd][rb-legacy]\n"),
        output(&format!("{}\n", bundle.display())),
    ]);
    let follower = ScriptedFollower::new(vec![
        line("{\"messageType\":\"Info\",\"eventMessage\":\"empty subsystem\",\"subsystem\":\"\",\"processID\":441}"),
        line(
            "{\"messageType\":\"Debug\",\"eventMessage\":\"Apple subsystem\",\"subsystem\":\"com.apple.network\",\"processID\":441}",
        ),
    ]);
    let session = Session::open().await;
    let provider = provider(executor).with_log_follower(follower.clone());
    let received = follow_all(&provider, &application_request(), &session).await;

    let entries: Vec<_> = received
        .iter()
        .map(|event| match event {
            LogFollowProviderEvent::Entry(entry) => entry,
            other => panic!("expected an application log entry, got {other:?}"),
        })
        .collect();
    assert_eq!(
        entries.iter().map(|entry| entry.message.as_str()).collect::<Vec<_>>(),
        ["empty subsystem", "Apple subsystem"]
    );
    assert_eq!(entries.iter().map(|entry| entry.severity).collect::<Vec<_>>(), [LogSeverity::Info, LogSeverity::Debug]);
    assert_eq!(entries[0].subsystem, None);
    assert_eq!(entries[1].subsystem.as_deref(), Some("com.apple.network"));
    assert_eq!(
        follower.commands()[0].arguments,
        [
            "simctl",
            "spawn",
            UDID,
            "log",
            "stream",
            "--style",
            "ndjson",
            "--level",
            "info",
            "--predicate",
            r#"process == "Sample" AND processImagePath ENDSWITH "/Sample \"Q\".app/Sample""#,
        ]
    );
}

async fn failed_application_follow(outcome: Outcome) -> TrailError {
    let executor = ScriptedExecutor::new([outcome]);
    let follower = ScriptedFollower::new(Vec::new());
    let session = Session::open().await;
    let provider = provider(executor.clone()).with_log_follower(follower.clone());
    let Err(error) = provider.follow_logs(&application_request(), &session.context()).await else {
        panic!("the follow must not open");
    };
    assert_eq!(executor.commands(), [launchctl_list()]);
    assert!(follower.commands().is_empty());
    assert_eq!(follower.close_count(), 0);
    error
}

#[tokio::test]
async fn a_stopped_application_never_opens_a_device_follow() {
    let error = failed_application_follow(output("123\t0\tUIKitApplication:com.example.Other[abcd]\n")).await;
    assert_eq!(error.code, TrailErrorCode::ApplicationNotRunning);
    assert!(error.retryable);
    assert!(error.details.contains(&TrailErrorDetail::new("applicationId", "com.example.Sample")));
}

#[tokio::test]
async fn a_failed_pid_lookup_stays_typed() {
    let failure =
        TrailError::new(TrailErrorCode::Timeout, "private launchctl timeout").detail("stderr", "must not escape");
    let error = failed_application_follow(Outcome::Failure(failure)).await;
    assert_eq!(error.code, TrailErrorCode::Timeout);
    assert!(error.retryable);
    assert!(!error.message.contains("private"));
    assert!(!error.details.contains(&TrailErrorDetail::new("stderr", "must not escape")));
}

#[tokio::test]
async fn cancelling_during_the_pid_lookup_opens_nothing() {
    let started = Arc::new(Notify::new());
    let executor = ScriptedExecutor::new([Outcome::Suspend(started.clone())]);
    let follower = ScriptedFollower::new(Vec::new());
    let session = Session::open().await;
    let provider = provider(executor.clone()).with_log_follower(follower.clone());
    let (request, context) = (application_request(), session.context());
    tokio::select! {
        _ = provider.follow_logs(&request, &context) => panic!("the lookup cannot end"),
        () = started.notified() => {}
    }
    assert_eq!(executor.commands(), [launchctl_list()]);
    assert!(follower.commands().is_empty());
    assert_eq!(follower.close_count(), 0);
}

#[test]
fn the_pid_needs_an_exact_label_and_a_positive_number() {
    let output = "99153\t0\tUIKitApplication:com.example.correct[abc][rb-legacy]
0\t0\tUIKitApplication:com.example.zero[abc][rb-legacy]
-11\t0\tUIKitApplication:com.example.negative[abc][rb-legacy]
123\t0\tUIKitApplication:com.example.correctSuffix[abc][rb-legacy]
456\t0\tUIKitApplication:com.acme.app+beta[abc][rb-legacy]";
    let pid = |application_id| application_process_id(output, application_id);
    assert_eq!(pid("com.example.correct"), Some(99153));
    assert_eq!(pid("com.example.zero"), None);
    assert_eq!(pid("com.example.negative"), None);
    assert_eq!(pid("com.example.correctSuffix"), Some(123));
    assert_eq!(pid("com.acme.app+beta"), Some(456));
}

#[tokio::test]
async fn the_process_follower_frames_lines_and_reports_a_failed_exit() {
    let script = "printf 'one\\r\\n\\ntoolongline\\ntwo'; printf 'broken' >&2; exit 3";
    let mut source =
        SubprocessIosSimulatorLogFollower.open(SimulatorCommand::new("/bin/sh", ["-c", script]), 8, 16).await.unwrap();
    let mut events = Vec::new();
    let error = loop {
        match source.events.next().await {
            Some(Ok(event)) => events.push(event),
            Some(Err(error)) => break error,
            None => panic!("the failed exit must be reported"),
        }
    };
    source.close().await;

    assert_eq!(
        events,
        [
            line("one"),
            IosSimulatorLogSourceEvent::Dropped { count: 1, reason: LogFollowSourceDropReason::OversizedLine },
            line("two"),
        ]
    );
    assert_eq!(error.message, "The iOS Simulator log stream exited unexpectedly.");
    assert_eq!(error.detail_value("exitCode"), Some("3"));
    assert_eq!(error.detail_value("stderr"), Some("broken"));
}

#[tokio::test]
async fn closing_the_process_follower_ends_the_process_without_an_error() {
    let mut source = SubprocessIosSimulatorLogFollower
        .open(SimulatorCommand::new("/bin/sh", ["-c", "echo ready; exec sleep 30"]), 64, 16)
        .await
        .unwrap();
    assert_eq!(source.events.next().await, Some(Ok(line("ready"))));
    source.close().await;
    assert_eq!(source.events.next().await, None);
}
