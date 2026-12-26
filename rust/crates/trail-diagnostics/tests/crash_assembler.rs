use std::collections::HashSet;
use std::sync::Arc;
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use trail_base::{DeviceId, DeviceNamespace};
use trail_diagnostics::*;

const APP: &str = "com.example.app";
const PROCESS: &str = "Example App";

fn t0() -> SystemTime {
    UNIX_EPOCH + Duration::from_secs(1_800_000_000)
}

fn at(offset: f64) -> SystemTime {
    let span = Duration::from_millis((offset.abs() * 1000.0).round() as u64);
    if offset < 0.0 { t0() - span } else { t0() + span }
}

fn device() -> DeviceId {
    DeviceId::new(DeviceNamespace::IosSimulator, "00008150-001A2B3C4D5E6F70").unwrap()
}

fn assembler_with(configuration: CrashAssemblerConfiguration, known: &[&str]) -> CrashAssembler {
    let counter = AtomicU32::new(0);
    CrashAssembler::new(
        device(),
        configuration,
        known.iter().map(|id| (*id).to_owned()).collect(),
        Arc::new(move |_| format!("CRASH{}", counter.fetch_add(1, Ordering::SeqCst) + 1)),
    )
}

fn assembler() -> CrashAssembler {
    assembler_with(CrashAssemblerConfiguration::default(), &[])
}

fn deadline_of(seconds: u64) -> CrashAssembler {
    let configuration =
        CrashAssemblerConfiguration { report_deadline: Duration::from_secs(seconds), ..Default::default() };
    assembler_with(configuration, &[])
}

fn source(kind: CrashSourceKind, excerpt: Option<&str>, offset: f64) -> CrashSource {
    CrashSource::new(kind, None, None, excerpt.map(str::to_owned), at(offset), None)
}

fn process_exit(pid: i32, offset: f64, signal: Option<i32>, core_dump: Option<bool>) -> CrashEvidence {
    CrashEvidence::ProcessExited(CrashProcessExit::new(
        pid,
        Some(APP.into()),
        PROCESS,
        at(offset),
        source(CrashSourceKind::ProcessExit, None, offset),
        signal,
        core_dump,
    ))
}

fn exit_of(pid: i32, offset: f64) -> CrashEvidence {
    process_exit(pid, offset, None, None)
}

fn exit(offset: f64) -> CrashEvidence {
    exit_of(42, offset)
}

fn fatal_exit(signal: i32, core_dump: Option<bool>, offset: f64) -> CrashEvidence {
    process_exit(42, offset, Some(signal), core_dump)
}

const SWIFT_MESSAGE: &str = "CrashFixtureView.swift:76: Fatal error: TRAIL-CRASH-V1:swift-fatal";

fn swift_signal_of(pid: i32, offset: f64) -> CrashEvidence {
    CrashEvidence::LogSignal(
        CrashLogSignal::new(
            Some(pid),
            at(offset),
            CrashKind::SwiftFatal,
            source(CrashSourceKind::ProcessLog, Some("raw"), offset),
        )
        .with_process_name(Some(PROCESS.into()))
        .with_message(Some(SWIFT_MESSAGE.into())),
    )
}

fn swift_signal(offset: f64) -> CrashEvidence {
    swift_signal_of(42, offset)
}

fn report_with(id: &str, pid: i32, app: &str, offset: f64, role: CrashProcessRole) -> CrashSystemReport {
    let mut report = CrashSystemReport::new(
        id,
        Some(pid),
        PROCESS,
        Some(app.into()),
        role,
        at(offset),
        CrashKind::Signal,
        CrashSource::new(CrashSourceKind::SystemReport, Some("/tmp/x.ips".into()), None, None, at(offset + 3.0), None),
    );
    report.exception =
        Some(CrashException::new(Some("EXC_BREAKPOINT".into()), Some("SIGTRAP".into()), None, None, None));
    report.crashed_thread = Some(CrashThread::new(
        Some(0),
        None,
        Some("com.apple.main-thread".into()),
        vec![
            CrashFrame {
                index: 0,
                image: Some("libswiftCore.dylib".into()),
                symbol: Some("_assertionFailure(_:_:file:line:flags:)".into()),
                ..Default::default()
            },
            CrashFrame {
                index: 1,
                symbol: Some("static CrashTrigger.fire(_:)".into()),
                file: Some("CrashFixtureView.swift".into()),
                line: Some(76),
                ..Default::default()
            },
        ],
    ));
    report
}

const REPORT_ID: &str = "5B5352F5-4D41-4DF8-BCD8-4E573BD618C6";

fn system_report(report: CrashSystemReport) -> CrashEvidence {
    CrashEvidence::SystemReport(Box::new(report), CrashDiscovery::Live)
}

fn report(offset: f64) -> CrashEvidence {
    system_report(report_with(REPORT_ID, 42, APP, offset, CrashProcessRole::Application))
}

fn history(id: &str, role: CrashProcessRole) -> CrashEvidence {
    CrashEvidence::SystemReport(Box::new(report_with(id, 42, APP, -100.0, role)), CrashDiscovery::History)
}

fn created(changes: &[CrashAssemblerChange]) -> &CrashReport {
    match changes {
        [CrashAssemblerChange::Created(report)] => report,
        other => panic!("expected one created crash, got {other:?}"),
    }
}

fn updated(changes: &[CrashAssemblerChange]) -> &CrashReport {
    match changes {
        [CrashAssemblerChange::Updated(report)] => report,
        other => panic!("expected one updated crash, got {other:?}"),
    }
}

fn kinds(report: &CrashReport) -> Vec<CrashSourceKind> {
    report.sources.iter().map(|source| source.kind).collect()
}

#[test]
fn an_exit_ended_by_a_fatal_signal_is_a_provisional_crash_at_once() {
    let mut assembler = assembler();
    let changes = assembler.ingest(fatal_exit(11, None, 0.0), t0());
    let report = created(&changes);
    assert_eq!(report.completeness, CrashCompleteness::Provisional);
    assert_eq!(report.pending_reason, Some(CrashPendingReason::AwaitingSystemReport));
    assert_eq!(report.pid, Some(42));
    assert_eq!(kinds(report), [CrashSourceKind::ProcessExit]);
    assert!(assembler.drain_dropped_exits().is_empty());
}

#[test]
fn a_core_dump_with_sigkill_is_a_crash_at_once() {
    let changes = assembler().ingest(fatal_exit(9, Some(true), 0.0), t0());
    assert_eq!(created(&changes).completeness, CrashCompleteness::Provisional);
}

#[test]
fn the_report_after_a_fatal_exit_completes_that_crash() {
    let mut assembler = assembler();
    let first = assembler.ingest(fatal_exit(11, None, 0.0), t0());
    let changes = assembler.ingest(report(-0.5), at(2.0));
    let completed = updated(&changes);
    assert_eq!(completed.id, created(&first).id);
    assert_eq!(completed.completeness, CrashCompleteness::Complete);
    assert_eq!(completed.system_report_id.as_deref(), Some(REPORT_ID));
    assert_eq!(kinds(completed), [CrashSourceKind::ProcessExit, CrashSourceKind::SystemReport]);
}

#[test]
fn sigkill_alone_is_no_crash_and_with_a_report_is_one_complete_crash() {
    let mut alone = assembler();
    assert!(alone.ingest(fatal_exit(9, None, 0.0), t0()).is_empty());
    assert!(alone.tick(at(120.0)).is_empty());
    assert_eq!(alone.drain_dropped_exits().len(), 1);

    let mut with_report = assembler();
    assert!(with_report.ingest(fatal_exit(9, None, 0.0), t0()).is_empty());
    let changes = with_report.ingest(report(-0.5), at(2.0));
    assert_eq!(created(&changes).completeness, CrashCompleteness::Complete);
}

#[test]
fn a_fatal_exit_trail_asked_for_is_never_a_crash() {
    let mut assembler = assembler();
    assembler.begin_expected_exit(Some(APP.into()), at(-1.0));
    assert!(assembler.ingest(fatal_exit(11, None, 0.0), t0()).is_empty());
}

#[test]
fn a_death_is_a_provisional_crash_with_the_message_logged_before_it() {
    let mut assembler = assembler();
    assert!(assembler.ingest(swift_signal(-0.2), t0()).is_empty());
    let changes = assembler.ingest(exit(0.0), t0());
    let report = created(&changes);
    assert_eq!(report.completeness, CrashCompleteness::Provisional);
    assert_eq!(report.pending_reason, Some(CrashPendingReason::AwaitingSystemReport));
    assert_eq!(report.kind, CrashKind::SwiftFatal);
    assert_eq!(report.message.as_deref(), Some(SWIFT_MESSAGE));
    assert_eq!(report.discovery, CrashDiscovery::Live);
    assert_eq!(kinds(report), [CrashSourceKind::ProcessExit, CrashSourceKind::ProcessLog]);
}

#[test]
fn a_line_read_after_the_exit_time_still_belongs_to_it() {
    let mut assembler = assembler();
    assert!(assembler.ingest(swift_signal(0.008), at(0.008)).is_empty());
    let first = assembler.ingest(exit(0.0), at(0.3));
    assert_eq!(created(&first).kind, CrashKind::SwiftFatal);
    assert!(created(&first).message.is_some());
    // The .ips writes the time in whole seconds: before the exit.
    let changes = assembler.ingest(report(-0.68), at(1.6));
    assert_eq!(updated(&changes).kind, CrashKind::SwiftFatal);
    assert_eq!(updated(&changes).completeness, CrashCompleteness::Complete);
}

#[test]
fn a_fatal_without_package_or_process_is_a_system_crash() {
    let mut nameless = CrashLogSignal::new(
        Some(24837),
        t0(),
        CrashKind::JavaException,
        source(CrashSourceKind::ProcessLog, Some("raw"), 0.0),
    )
    .with_message(Some("java.lang.RuntimeException: could not connect".into()));
    nameless.is_fatal = true;
    let changes = assembler().ingest(CrashEvidence::LogSignal(nameless), t0());
    assert_eq!(created(&changes).process_role, CrashProcessRole::System);
}

#[test]
fn a_late_signal_without_pid_never_attaches_to_an_earlier_exit() {
    let mut assembler = assembler();
    let pidless =
        CrashLogSignal::new(None, at(3.0), CrashKind::JsFatal, source(CrashSourceKind::ProcessLog, Some("raw"), 3.0))
            .with_application_id(Some(APP.into()))
            .with_message(Some("late".into()));
    assembler.ingest(CrashEvidence::LogSignal(pidless), at(3.0));
    assert!(assembler.ingest(exit(0.0), at(3.3)).is_empty());
}

#[test]
fn the_system_report_completes_the_provisional_crash() {
    let mut assembler = assembler();
    assembler.ingest(swift_signal(-0.2), t0());
    let first = assembler.ingest(exit(0.0), t0());
    let changes = assembler.ingest(report(-0.1), at(3.0));
    let completed = updated(&changes);
    assert_eq!(completed.id, created(&first).id);
    assert_eq!(completed.completeness, CrashCompleteness::Complete);
    assert_eq!(completed.pending_reason, None);
    // swift_fatal from the log outranks the report's bare signal.
    assert_eq!(completed.kind, CrashKind::SwiftFatal);
    assert_eq!(completed.message.as_deref(), Some(SWIFT_MESSAGE));
    assert_eq!(completed.exception.as_ref().and_then(|exception| exception.signal.as_deref()), Some("SIGTRAP"));
    assert_eq!(completed.crashed_thread.as_ref().map(|thread| thread.frames.len()), Some(2));
    assert_eq!(completed.system_report_id.as_deref(), Some(REPORT_ID));
    assert_eq!(completed.sources.last().map(|source| source.kind), Some(CrashSourceKind::SystemReport));
}

#[test]
fn a_report_of_another_pid_or_app_never_completes_the_crash() {
    let mut assembler = assembler();
    assembler.ingest(exit(0.0), t0());
    let other_pid =
        assembler.ingest(system_report(report_with("A", 43, APP, 0.0, CrashProcessRole::Application)), t0());
    assert_eq!(created(&other_pid).pid, Some(43));
    assert_eq!(created(&other_pid).completeness, CrashCompleteness::Complete);
    let other_app = assembler
        .ingest(system_report(report_with("B", 42, "com.example.other", 0.0, CrashProcessRole::Application)), t0());
    created(&other_app);
}

#[test]
fn the_next_deadline_is_the_earliest_wait_and_none_when_nothing_waits() {
    let mut assembler = deadline_of(10);
    assert_eq!(assembler.next_deadline(), None);
    assembler.ingest(exit_of(7, 2.0), t0());
    assert_eq!(assembler.next_deadline(), Some(at(12.0)));
    assembler.ingest(swift_signal(-0.1), t0());
    assembler.ingest(exit(0.0), t0());
    assert_eq!(assembler.next_deadline(), Some(at(10.0)));
    assembler.ingest(report(0.0), at(1.0));
    assert_eq!(assembler.next_deadline(), Some(at(12.0)));
    assembler.tick(at(12.0));
    assert_eq!(assembler.next_deadline(), None);
}

#[test]
fn past_the_deadline_the_report_is_not_found_and_a_late_one_still_completes() {
    let mut assembler = deadline_of(10);
    assembler.ingest(swift_signal(-0.1), t0());
    assembler.ingest(exit(0.0), t0());
    assert!(assembler.tick(at(5.0)).is_empty());
    let expired = assembler.tick(at(10.0));
    assert_eq!(updated(&expired).pending_reason, Some(CrashPendingReason::SystemReportNotFound));
    assert_eq!(updated(&expired).completeness, CrashCompleteness::Provisional);
    assert!(assembler.tick(at(11.0)).is_empty());
    let late = assembler.ingest(report(0.0), at(20.0));
    assert_eq!(updated(&late).completeness, CrashCompleteness::Complete);
}

#[test]
fn an_exit_trail_asked_for_is_never_a_crash_nor_is_its_report() {
    let mut assembler = assembler();
    let token = assembler.begin_expected_exit(Some(APP.into()), t0());
    assert!(assembler.ingest(exit(0.3), at(0.3)).is_empty());
    assembler.settle_expected_exit(token, at(0.5), ExpectedExitBook::DEFAULT_GRACE);
    assert!(assembler.ingest(report(0.3), at(4.0)).is_empty());
    // After the grace, the same app crashing again is a crash.
    assembler.ingest(swift_signal_of(50, 9.9), at(9.9));
    assert_eq!(assembler.ingest(exit_of(50, 10.0), at(10.0)).len(), 1);
}

#[test]
fn a_device_wide_expected_exit_covers_every_app() {
    let mut book = ExpectedExitBook::new();
    let token = book.begin(Some("com.a".into()), t0());
    assert!(book.covers(Some("com.a"), None, at(1.0)));
    assert!(!book.covers(Some("com.b"), None, at(1.0)));
    assert!(!book.covers(None, None, at(1.0)));
    book.settle(token, at(2.0), Duration::from_secs(2));
    assert!(book.covers(Some("com.a"), None, at(4.0)));
    assert!(!book.covers(Some("com.a"), None, at(4.1)));
    book.begin(None, t0());
    assert!(book.covers(Some("com.b"), None, at(1.0)));
    assert!(book.covers(None, None, at(1.0)));
}

#[test]
fn an_expected_exit_covers_only_a_process_that_already_ran() {
    let mut book = ExpectedExitBook::new();
    book.begin(Some("com.a".into()), t0());
    assert!(book.covers(Some("com.a"), Some(at(-60.0)), at(1.0)));
    assert!(!book.covers(Some("com.a"), Some(at(0.5)), at(1.0)));
}

#[test]
fn a_relaunched_app_that_crashes_is_a_crash_and_the_old_exit_is_not() {
    let mut assembler = assembler();
    let started =
        |pid, offset| CrashEvidence::ProcessStarted(CrashProcessStart::new(pid, Some(APP.into()), "P", at(offset)));
    assembler.ingest(started(42, -60.0), at(-60.0));
    let token = assembler.begin_expected_exit(Some(APP.into()), t0());
    assert!(assembler.ingest(exit_of(42, 0.2), at(0.2)).is_empty());
    assembler.ingest(started(43, 0.4), at(0.4));
    assembler.settle_expected_exit(token, at(0.5), ExpectedExitBook::DEFAULT_GRACE);
    assembler.ingest(swift_signal_of(43, 1.1), at(1.1));
    let crash = assembler.ingest(exit_of(43, 1.2), at(1.2));
    assert_eq!(created(&crash).pid, Some(43));
}

#[test]
fn a_deleted_crash_stays_gone() {
    let mut assembler = assembler();
    assembler.ingest(swift_signal(-0.1), t0());
    let first = assembler.ingest(exit(0.0), t0());
    let id = created(&first).id.clone();
    assembler.forget(&HashSet::from([id.clone()]));
    assert!(assembler.tick(at(31.0)).is_empty());
    let late = report_with(REPORT_ID, 42, APP, 0.5, CrashProcessRole::Application);
    assert!(assembler.belongs_to_forgotten(&late));
    assert!(assembler.ingest(system_report(late), at(32.0)).is_empty());
    assert!(assembler.ingest(swift_signal(0.5), at(32.0)).is_empty());
    assert_eq!(assembler.tracked_report(&id), None);
}

#[test]
fn known_reports_are_ignored_and_history_comes_in_as_history() {
    let mut assembler = assembler_with(CrashAssemblerConfiguration::default(), &["OLD"]);
    assert!(assembler.ingest(history("OLD", CrashProcessRole::Application), t0()).is_empty());
    let fresh = assembler.ingest(history("NEW", CrashProcessRole::System), t0());
    let report = created(&fresh);
    assert_eq!(report.discovery, CrashDiscovery::History);
    assert_eq!(report.process_role, CrashProcessRole::System);
    assert_eq!(report.completeness, CrashCompleteness::Complete);
    assert!(assembler.ingest(history("NEW", CrashProcessRole::Application), t0()).is_empty());
}

#[test]
fn a_second_notice_of_the_same_death_adds_nothing() {
    let mut assembler = assembler();
    assembler.ingest(swift_signal(-0.1), t0());
    assert_eq!(assembler.ingest(exit(0.0), t0()).len(), 1);
    assert!(assembler.ingest(exit(1.0), at(1.0)).is_empty());
}

#[test]
fn a_crash_log_long_before_is_not_evidence_and_one_right_after_is() {
    let mut assembler = assembler();
    assembler.ingest(swift_signal(-60.0), at(-60.0));
    assert!(assembler.ingest(exit(0.0), t0()).is_empty());
    let late = assembler.ingest(swift_signal(1.0), at(1.0));
    let report = created(&late);
    assert_eq!(report.kind, CrashKind::SwiftFatal);
    assert_eq!(report.occurred_at, t0());
    assert_eq!(kinds(report), [CrashSourceKind::ProcessExit, CrashSourceKind::ProcessLog]);
}

#[test]
fn an_exit_without_evidence_is_dropped_at_the_deadline() {
    let mut assembler = deadline_of(10);
    assert!(assembler.ingest(exit(0.0), t0()).is_empty());
    assert!(assembler.tick(at(5.0)).is_empty());
    assert!(assembler.drain_dropped_exits().is_empty());
    assert!(assembler.tick(at(10.0)).is_empty());
    let dropped: Vec<i32> = assembler.drain_dropped_exits().iter().map(|exit| exit.pid).collect();
    assert_eq!(dropped, [42]);
    assert!(assembler.drain_dropped_exits().is_empty());
}

#[test]
fn a_report_of_a_bare_exit_makes_one_complete_crash_born_at_the_exit() {
    let mut assembler = assembler();
    assert!(assembler.ingest(exit(0.0), t0()).is_empty());
    let changes = assembler.ingest(report(-0.1), at(3.0));
    let report = created(&changes);
    assert_eq!(report.completeness, CrashCompleteness::Complete);
    assert_eq!(report.occurred_at, t0());
    assert_eq!(kinds(report), [CrashSourceKind::ProcessExit, CrashSourceKind::SystemReport]);
    assert!(assembler.tick(at(60.0)).is_empty());
    assert!(assembler.drain_dropped_exits().is_empty());
}

#[test]
fn kind_only_rises() {
    assert_eq!(CrashKind::Unknown.raised(CrashKind::Signal), CrashKind::Signal);
    assert_eq!(CrashKind::SwiftFatal.raised(CrashKind::Signal), CrashKind::SwiftFatal);
    assert_eq!(CrashKind::ObjcException.raised(CrashKind::JsFatal), CrashKind::JsFatal);
    assert_eq!(CrashKind::JsFatal.raised(CrashKind::Unknown), CrashKind::JsFatal);
}

#[test]
fn the_summary_keeps_leading_and_located_frames_and_bounds_the_message() {
    let mut frames: Vec<CrashFrame> =
        (0..20).map(|index| CrashFrame { index, symbol: Some(format!("f{index}")), ..Default::default() }).collect();
    frames[15] = CrashFrame {
        index: 15,
        symbol: Some("app".into()),
        file: Some("App.swift".into()),
        line: Some(9),
        ..Default::default()
    };
    let mut report = CrashReport::new(
        "X",
        device(),
        Some(APP.into()),
        "P",
        Some(1),
        CrashProcessRole::Application,
        CrashDiscovery::Live,
        CrashKind::Signal,
        CrashCompleteness::Complete,
        t0(),
    );
    report.message = Some("é".repeat(2_000));
    report.crashed_thread = Some(CrashThread::new(Some(0), None, None, frames));
    let summary = CrashReportSummary::new(&report);
    let indexes: Vec<i64> = summary.frames.iter().map(|frame| frame.index).collect();
    assert_eq!(indexes, [0, 1, 2, 3, 4, 5, 6, 7, 15]);
    assert!(summary.message.as_ref().unwrap().len() <= CrashReportSummary::MAXIMUM_MESSAGE_BYTES);
    assert!(summary.headline().starts_with('é'));
}

#[test]
fn a_crash_report_round_trips_with_the_wire_keys() {
    let changes = assembler().ingest(history("NEW", CrashProcessRole::System), t0());
    let report = created(&changes);
    let json = serde_json::to_value(report).unwrap();
    for key in
        ["deviceId", "applicationId", "processName", "processRole", "occurredAt", "crashedThread", "systemReportId"]
    {
        assert!(json.get(key).is_some(), "{key}");
    }
    assert!(json.get("pendingReason").is_none());
    assert_eq!(json["occurredAt"], "2027-01-15T07:58:20.000Z");
    assert_eq!(&serde_json::from_value::<CrashReport>(json).unwrap(), report);
}
