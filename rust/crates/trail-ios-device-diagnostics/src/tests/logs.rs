use std::path::Path;
use std::sync::Arc;

use trail_base::{TrailErrorCode, TrailResult};
use trail_device::{DeviceDisconnection, DiagnosticField};
use trail_diagnostics::{
    LogBackfillLimits, LogBackfillProviderPayload, LogBackfillRequest, LogBackfillScope, LogFollowDrop,
    LogFollowDropReason, LogFollowProviderEvent, LogFollowProviderSubscription, LogFollowRequest, LogSeverity,
};
use trail_ios_device_contracts::*;
use trail_runtime::SessionComponentFailure;

use super::support::*;
use crate::{
    IosDeviceApplicationProcessResolver, IosDeviceBackfillTarget, IosDeviceCallError, IosDeviceDiagnosticsProvider,
    IosDeviceLogRecordMapper, IosDeviceLogRing, IosDeviceLogsErrors, IosDeviceToolsPolicy,
};

fn follow_request(scope: LogBackfillScope, application_id: Option<&str>) -> LogFollowRequest {
    LogFollowRequest::new(scope, application_id.map(str::to_owned), None).unwrap()
}

async fn open(fake: &FakeDevice, request: LogFollowRequest) -> LogFollowProviderSubscription {
    IosDeviceDiagnosticsProvider::open_follow(&request, fake, &device_id(), None).await.unwrap()
}

async fn collect(subscription: &mut LogFollowProviderSubscription, count: usize) -> Vec<LogFollowProviderEvent> {
    let mut received = Vec::new();
    while received.len() < count {
        received.push(subscription.events.next().await.expect("the follow ended").unwrap());
    }
    received
}

fn dropped(count: i64, reason: LogFollowDropReason) -> LogFollowProviderEvent {
    LogFollowProviderEvent::Dropped(LogFollowDrop::new(count, reason).unwrap())
}

fn entry(event: &LogFollowProviderEvent) -> &trail_diagnostics::LogEntry {
    match event {
        LogFollowProviderEvent::Entry(entry) => entry,
        other => panic!("expected an entry, got {other:?}"),
    }
}

fn trail_code(error: &IosDeviceCallError) -> TrailErrorCode {
    match error {
        IosDeviceCallError::Trail(error) => error.code,
        IosDeviceCallError::Service(failure) => panic!("expected a TrailError, got {failure:?}"),
    }
}

#[tokio::test]
async fn follow_of_the_device_streams_without_a_pid_filter() {
    let fake = FakeDevice::default();
    let mut subscription = open(&fake, follow_request(LogBackfillScope::Device, None)).await;
    assert_eq!(fake.record(|record| record.stream_pids.clone()), [None]);

    let mut tick = log_entry(412, "debug", "tick");
    tick.subsystem = None;
    fake.push_batch(&batch(vec![log_entry(412, "error", "boom"), tick]));
    let received = collect(&mut subscription, 2).await;
    let (first, second) = (entry(&received[0]), entry(&received[1]));
    assert_eq!(first.message, "boom");
    assert_eq!(first.severity, LogSeverity::Error);
    assert_eq!(first.subsystem.as_deref(), Some("com.example.app"));
    assert_eq!(first.process_id, Some(412));
    assert_eq!(second.severity, LogSeverity::Debug);
    assert_eq!(second.tag.as_deref(), Some("net"));
    subscription.close().await;
    assert_eq!(fake.record(|record| record.log_channels[0].close_count()), 1);
}

#[tokio::test]
async fn counts_the_library_reports_are_told_before_the_entries() {
    let fake = FakeDevice::default();
    let mut subscription = open(&fake, follow_request(LogBackfillScope::Device, None)).await;
    let mut lossy = batch(vec![log_entry(412, "info", "hello")]);
    lossy.dropped = 5;
    lossy.malformed = 2;
    fake.push_batch(&lossy);
    let received = collect(&mut subscription, 3).await;
    assert_eq!(received[0], dropped(5, LogFollowDropReason::BufferOverflow));
    assert_eq!(received[1], dropped(2, LogFollowDropReason::MalformedSourceLine));
    assert_eq!(entry(&received[2]).message, "hello");
    subscription.close().await;
}

#[tokio::test]
async fn an_unreadable_element_is_one_malformed_drop() {
    let fake = FakeDevice::default();
    let mut subscription = open(&fake, follow_request(LogBackfillScope::Device, None)).await;
    fake.push(IosDeviceChannelEvent::Element(br#"{"nope":1}"#.to_vec()));
    let received = collect(&mut subscription, 1).await;
    assert_eq!(received, [dropped(1, LogFollowDropReason::MalformedSourceLine)]);
    subscription.close().await;
}

#[tokio::test]
async fn application_follow_filters_on_the_apps_main_process() {
    let fake = FakeDevice::new(Script {
        apps: vec![example_app()],
        processes: vec![
            process(900, &format!("file://{EXAMPLE_APP_PATH}/PlugIns/Share.appex/Share")),
            process(412, EXAMPLE_EXECUTABLE),
        ],
        ..Script::default()
    });
    let subscription = open(&fake, follow_request(LogBackfillScope::Application, Some("com.example.app"))).await;
    assert_eq!(fake.record(|record| record.stream_pids.clone()), [Some(412)]);
    assert_eq!(fake.record(|record| record.stream_lines.clone()), [IosDeviceLogLines::AllButDebug]);
    subscription.close().await;
}

#[tokio::test]
async fn an_application_not_running_or_not_installed_is_its_own_error() {
    let fake = FakeDevice::new(Script { apps: vec![example_app()], ..Script::default() });
    let request = follow_request(LogBackfillScope::Application, Some("com.example.app"));
    assert!(IosDeviceDiagnosticsProvider::open_follow(&request, &fake, &device_id(), None).await.is_err());
    let not_running =
        IosDeviceDiagnosticsProvider::resolve_process_id("com.example.app", &fake, &device_id()).await.unwrap_err();
    assert_eq!(trail_code(&not_running), TrailErrorCode::ApplicationNotRunning);
    let not_installed =
        IosDeviceDiagnosticsProvider::resolve_process_id("com.other.app", &fake, &device_id()).await.unwrap_err();
    assert_eq!(trail_code(&not_installed), TrailErrorCode::ApplicationNotInstalled);
    assert!(fake.record(|record| record.stream_pids.is_empty()));
}

#[tokio::test]
async fn the_channel_ending_with_a_failure_ends_the_stream_with_a_trail_error() {
    let fake = FakeDevice::default();
    let mut subscription = open(&fake, follow_request(LogBackfillScope::Device, None)).await;
    fake.push(IosDeviceChannelEvent::Ended(Some(IosDeviceServiceFailure::Unavailable("tunnel gone".into()))));
    let ended: Option<TrailResult<LogFollowProviderEvent>> = subscription.events.next().await;
    let error = ended.expect("a failure").unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert!(error.retryable);
    assert!(error.is_generation_intact());
    assert!(!error.is_device_disconnection());
    subscription.close().await;
}

#[tokio::test]
async fn a_failed_open_surfaces_the_service_failure() {
    let failure = IosDeviceServiceFailure::Unsupported("no relay".into());
    let fake = FakeDevice::new(Script { failure: Some(failure.clone()), ..Script::default() });
    let error = IosDeviceDiagnosticsProvider::open_follow(
        &follow_request(LogBackfillScope::Device, None),
        &fake,
        &device_id(),
        None,
    )
    .await
    .err()
    .expect("a failure");
    assert_eq!(error, IosDeviceCallError::Service(failure.clone()));
    let mapped = IosDeviceLogsErrors::trail_error(&failure, "log follow", &device_id());
    assert_eq!(mapped.code, TrailErrorCode::CapabilityUnavailable);
}

#[tokio::test]
async fn the_export_asks_the_device_for_the_archive_and_nothing_else() {
    let fake = FakeDevice::new(Script { archive_bytes: 2_048, ..Script::default() });
    let destination = Path::new("/tmp/trail-test.tar");
    let since = at(1_764_000_000);
    let bytes = IosDeviceDiagnosticsProvider::export_archive(&fake, since, destination, 4_096).await.unwrap();
    assert_eq!(bytes, 2_048);
    assert_eq!(fake.record(|record| record.archives.clone()), [(since, 4_096, destination.to_owned())]);
}

#[tokio::test]
async fn the_backfill_target_resolves_running_and_closed_apps() {
    let running = FakeDevice::new(Script {
        apps: vec![example_app()],
        processes: vec![process(412, &format!("{EXAMPLE_APP_PATH}/Example"))],
        ..Script::default()
    });
    let closed = FakeDevice::new(Script { apps: vec![example_app()], ..Script::default() });
    let application =
        LogBackfillRequest::with_defaults(LogBackfillScope::Application, Some("com.example.app".to_owned())).unwrap();
    let missing =
        LogBackfillRequest::with_defaults(LogBackfillScope::Application, Some("com.missing.app".to_owned())).unwrap();
    let device = LogBackfillRequest::with_defaults(LogBackfillScope::Device, None).unwrap();
    let id = device_id();

    let target = IosDeviceDiagnosticsProvider::backfill_target(&application, &running, &id).await.unwrap();
    let bundle_path = Some(EXAMPLE_APP_PATH.to_owned());
    assert_eq!(target, IosDeviceBackfillTarget { process_id: Some(412), bundle_path: bundle_path.clone() });
    let target = IosDeviceDiagnosticsProvider::backfill_target(&application, &closed, &id).await.unwrap();
    assert_eq!(target, IosDeviceBackfillTarget { process_id: None, bundle_path });
    let error = IosDeviceDiagnosticsProvider::backfill_target(&missing, &closed, &id).await.unwrap_err();
    assert_eq!(trail_code(&error), TrailErrorCode::ApplicationNotInstalled);
    let target = IosDeviceDiagnosticsProvider::backfill_target(&device, &running, &id).await.unwrap();
    assert_eq!(target, IosDeviceBackfillTarget { process_id: None, bundle_path: None });
    assert!(running.record(|record| record.archives.is_empty()));
}

#[tokio::test]
async fn a_backfill_of_an_exited_app_returns_the_captured_lines() {
    let now = at(1_764_000_050);
    let fake = FakeDevice::new(Script { apps: vec![example_app()], ..Script::default() });
    let clock: crate::IosDeviceDiagnosticsClock = Arc::new(move || now);
    let ring = IosDeviceLogRing::of(&fake, &IosDeviceToolsPolicy::default(), &clock);
    let mut subscription = IosDeviceDiagnosticsProvider::open_follow(
        &follow_request(LogBackfillScope::Device, None),
        &fake,
        &device_id(),
        Some(ring.clone()),
    )
    .await
    .unwrap();
    let mut noise = log_entry(901, "info", "noise");
    noise.process = "Other".to_owned();
    noise.process_path = "/private/var/containers/Bundle/Application/Y/Other.app/Other".to_owned();
    fake.push_batch(&batch(vec![log_entry(412, "fault", "crash reason"), noise]));
    // Drain the stream so the pump has finished appending both entries to the ring.
    collect(&mut subscription, 2).await;

    let request = LogBackfillRequest::new(
        LogBackfillScope::Application,
        Some("com.example.app".to_owned()),
        LogBackfillLimits::DEFAULT_LIMIT,
        300,
        None,
    )
    .unwrap();
    let target = IosDeviceDiagnosticsProvider::backfill_target(&request, &fake, &device_id()).await.unwrap();
    let since = now - std::time::Duration::from_secs(300);
    let read = ring.read(since, target.process_id, target.bundle_path.as_deref(), request.limit as usize);
    let payload = IosDeviceDiagnosticsProvider::adding_redaction_diagnostic(
        IosDeviceDiagnosticsProvider::backfill_payload(read, &request, since),
    );

    let messages: Vec<&str> = payload.entries.iter().map(|entry| entry.message.as_str()).collect();
    assert_eq!(messages, ["crash reason"]);
    assert_eq!(payload.coverage_start, Some(now));
    let codes: Vec<&str> = payload.diagnostics.iter().map(|diagnostic| diagnostic.code.as_str()).collect();
    assert_eq!(codes, ["ios_device_log_backfill_partial"]);
    subscription.close().await;
}

#[test]
fn a_backfill_that_read_private_values_says_so() {
    let redacted = IosDeviceLogRecordMapper::entry(&log_entry(412, "info", "user <private> signed in"));
    let plain = IosDeviceLogRecordMapper::entry(&log_entry(412, "info", "ok"));
    let payload = IosDeviceDiagnosticsProvider::adding_redaction_diagnostic(LogBackfillProviderPayload {
        entries: vec![redacted.clone(), plain.clone(), redacted],
        ..LogBackfillProviderPayload::default()
    });
    assert_eq!(payload.diagnostics.len(), 1);
    assert_eq!(payload.diagnostics[0].code, "ios_device_log_values_redacted");
    assert_eq!(payload.diagnostics[0].fields, [DiagnosticField::new("count", "2")]);
    let untouched = IosDeviceDiagnosticsProvider::adding_redaction_diagnostic(LogBackfillProviderPayload {
        entries: vec![plain],
        ..LogBackfillProviderPayload::default()
    });
    assert!(untouched.diagnostics.is_empty());
}

#[test]
fn a_record_maps_to_the_neutral_model() {
    let entry = IosDeviceLogRecordMapper::entry(&log_entry(412, "fault", "hello"));
    assert_eq!(entry.severity, LogSeverity::Critical);
    assert_eq!(entry.source_level.as_deref(), Some("fault"));
    assert_eq!(entry.process_id, Some(412));
    assert_eq!(entry.thread_id, Some(7));
    assert_eq!(entry.process.as_deref(), Some("Example"));
    assert!(entry.source_timestamp.as_deref().is_some_and(|stamp| stamp.starts_with("2025-11-24T")));
    assert!(entry.raw.contains(r#""message":"hello""#));
    assert_eq!(IosDeviceLogRecordMapper::severity("other"), LogSeverity::Unknown);
    assert_eq!(IosDeviceLogRecordMapper::severity("notice"), LogSeverity::Notice);
}

#[test]
fn the_main_process_sits_directly_in_the_app_directory() {
    let apps = [example_app()];
    let processes = [
        process(30, &format!("file://{EXAMPLE_APP_PATH}/PlugIns/W.appex/W")),
        process(20, "file:///var/containers/Bundle/Application/X/Example.app/Example"),
        process(10, "file:///private/var/containers/Bundle/Application/Y/Other.app/Other"),
        IosDeviceProcess { pid: 5, executable: None },
    ];
    assert_eq!(IosDeviceApplicationProcessResolver::resolve("com.example.app", &apps, &processes), (Some(20), true));
    assert_eq!(IosDeviceApplicationProcessResolver::resolve("com.nope", &apps, &processes), (None, false));
    assert_eq!(IosDeviceApplicationProcessResolver::normalized("file:///private/var/a%20b/"), "/var/a b");
}

#[test]
fn the_policy_keeps_the_raw_tail_within_the_request_and_the_maximum() {
    let policy = IosDeviceToolsPolicy::default();
    let request = |limit| LogBackfillRequest::new(LogBackfillScope::Device, None, limit, 30, None).unwrap();
    assert_eq!(policy.raw_tail_capacity(&request(10)), 1_000);
    assert_eq!(
        policy.raw_tail_capacity(&request(LogBackfillLimits::MAXIMUM_LIMIT)),
        LogBackfillLimits::MAXIMUM_LIMIT as usize + 2
    );
    assert_eq!(policy.log_archive_size_limit_bytes, 64 * 1_024 * 1_024);
}

#[test]
fn a_batch_decodes_from_the_librarys_json() {
    let json = r#"{"entries":[{"pid":1,"threadId":2,"timestampMicros":3,"level":"info","process":"p",
        "processPath":"/x/p","image":"i","subsystem":null,"category":null,"message":"m","truncated":true}],
        "dropped":4,"malformed":0}"#;
    let batch = IosDeviceLogBatch::decode(json.as_bytes()).unwrap();
    assert_eq!(batch.dropped, 4);
    assert!(batch.entries[0].truncated);
    assert_eq!(batch.entries[0].subsystem, None);
}
