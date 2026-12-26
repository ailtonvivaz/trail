//! Reports of the sample app's Crash fixture (iOS 26.2 Simulator).

use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use trail_diagnostics::{
    CrashApplicationInfo, CrashAttachment, CrashKind, CrashProcessRole, CrashSourceKind, CrashSystemReport,
};
use trail_ios_shared::{IosCrashReport, IosCrashReportFailure, IosCrashReportParser};

const UDID: &str = "D5412577-3A1C-4C1A-9BD7-FCFBE3BA26FB";

fn captured_at() -> SystemTime {
    UNIX_EPOCH + Duration::from_secs(1_800_000_000)
}

fn fixture(kind: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../Tests/Fixtures/CrashReports/ios-simulator")
        .join(format!("{kind}.ips"))
}

fn parse(kind: &str) -> IosCrashReport {
    let path = fixture(kind);
    IosCrashReportParser.parse(&std::fs::read(&path).unwrap(), &path, captured_at()).unwrap()
}

fn report(kind: &str) -> CrashSystemReport {
    parse(kind).report
}

fn parse_text(header: &str, payload: &str, path: &str) -> IosCrashReport {
    IosCrashReportParser.parse(format!("{header}\n{payload}").as_bytes(), Path::new(path), captured_at()).unwrap()
}

fn info(version: &str, build: &str) -> Option<CrashApplicationInfo> {
    Some(CrashApplicationInfo::new(Some(version.to_owned()), Some(build.to_owned())))
}

#[test]
fn swift_fatal_names_device_process_signal_and_the_app_frame_in_source() {
    let parsed = parse("swift-fatal");
    let report = parsed.report;
    assert_eq!(parsed.simulator_udid.as_deref(), Some(UDID));
    assert_eq!(report.system_report_id, "5B5352F5-4D41-4DF8-BCD8-4E573BD618C6");
    assert_eq!(report.pid, Some(92810));
    assert_eq!(report.process_name, "Trail Native Sample iOS");
    assert_eq!(report.application_id.as_deref(), Some("com.trail.sample.nativeios"));
    assert_eq!(report.process_role, CrashProcessRole::Application);
    assert_eq!(report.kind, CrashKind::Signal);
    let exception = report.exception.unwrap();
    assert_eq!(exception.exception_type.as_deref(), Some("EXC_BREAKPOINT"));
    assert_eq!(exception.signal.as_deref(), Some("SIGTRAP"));
    assert_eq!(exception.termination.as_deref(), Some("Trace/BPT trap: 5"));
    // The .ips never carries the process's message (no `asi` field).
    assert_eq!(report.message, None);
    assert_eq!(report.application, info("1.0.0", "1"));
    let thread = report.crashed_thread.unwrap();
    assert_eq!(thread.index, Some(0));
    assert_eq!(thread.queue.as_deref(), Some("com.apple.main-thread"));
    assert_eq!(thread.frames.len(), 9);
    assert_eq!(thread.frames[0].symbol.as_deref(), Some("_assertionFailure(_:_:file:line:flags:)"));
    assert_eq!(thread.frames[0].image.as_deref(), Some("libswiftCore.dylib"));
    assert_eq!(thread.frames[1].symbol.as_deref(), Some("static CrashTrigger.fire(_:)"));
    assert_eq!(thread.frames[1].file.as_deref(), Some("CrashFixtureView.swift"));
    assert_eq!(thread.frames[1].line, Some(76));
    assert_eq!(thread.frames[1].image.as_deref(), Some("Trail Native Sample iOS.debug.dylib"));
    assert_eq!(report.source.kind, CrashSourceKind::SystemReport);
    assert!(report.source.reference.unwrap().ends_with("swift-fatal.ips"));
    assert_eq!(report.attachment, Some(CrashAttachment::File(fixture("swift-fatal"))));
}

#[test]
fn capture_time_keeps_its_fraction_and_its_offset() {
    let occurred = report("swift-fatal").occurred_at;
    // 13:45:38.5749 -0300, which is 2026-11-07T16:45:38.5749Z.
    let expected = UNIX_EPOCH + Duration::from_secs_f64(1_794_069_938.574_9);
    let difference = occurred.duration_since(expected).unwrap_or_else(|error| error.duration());
    assert!(difference < Duration::from_micros(500), "{difference:?}");
    let date = IosCrashReportParser::date;
    assert!(date("2026-11-07 13:45:41.00 -0300").is_some());
    assert!(date("2026-11-07 13:45:41 +0530").is_some());
    assert!(date("2026-11-07T13:45:41Z").is_none());
    // Untrusted input never panics.
    assert!(date("2026-11-07 13:45:. -0300").is_none());
    assert!(date("99999999999-11-07 13:45:41 -0300").is_none());
    assert!(date("2026-11-07 13:45:41.1e5 -0300").is_none());
}

#[test]
fn objc_exception_takes_its_kind_and_throw_site_from_the_last_exception_backtrace() {
    let report = report("objc-exception");
    assert_eq!(report.kind, CrashKind::ObjcException);
    assert_eq!(report.exception.unwrap().signal.as_deref(), Some("SIGABRT"));
    let frames = report.exception_frames.unwrap();
    assert_eq!(frames.len(), 11);
    assert_eq!(frames[1].symbol.as_deref(), Some("objc_exception_throw"));
    assert_eq!(frames[3].file.as_deref(), Some("CrashFixtureView.swift"));
    assert_eq!(frames[3].line, Some(82));
    assert_eq!(report.crashed_thread.unwrap().frames.len(), 19);
}

#[test]
fn bad_access_has_the_faulting_address_in_its_subtype() {
    let report = report("bad-access");
    let exception = report.exception.unwrap();
    assert_eq!(exception.exception_type.as_deref(), Some("EXC_BAD_ACCESS"));
    assert_eq!(exception.signal.as_deref(), Some("SIGSEGV"));
    assert_eq!(exception.subtype.as_deref(), Some("KERN_INVALID_ADDRESS at 0x0000000000000010"));
    assert_eq!(exception.termination.as_deref(), Some("Segmentation fault: 11"));
    assert_eq!(report.crashed_thread.unwrap().frames[0].line, Some(86));
}

#[test]
fn abort_has_the_app_frame_below_abort() {
    let report = report("abort");
    assert_eq!(report.exception.unwrap().signal.as_deref(), Some("SIGABRT"));
    let frames = report.crashed_thread.unwrap().frames;
    assert_eq!(frames[2].symbol.as_deref(), Some("abort"));
    assert_eq!(frames[3].line, Some(88));
}

#[test]
fn the_faulting_background_thread_is_the_named_one_not_the_main_thread() {
    let thread = report("background-thread").crashed_thread.unwrap();
    assert_eq!(thread.index, Some(7));
    assert_eq!(thread.name.as_deref(), Some("trail.crash-fixture"));
    assert_eq!(thread.queue, None);
    assert_eq!(thread.frames[1].line, Some(92));
}

#[test]
fn a_first_party_process_without_a_bundle_is_a_system_crash() {
    let header = r#"{"bug_type":"309","incident_id":"I-1","name":"SpringBoard","is_first_party":1,"timestamp":"2026-11-07 13:24:39.00 -0300"}"#;
    let payload = r#"{"pid":77,"procName":"SpringBoard","coalitionName":"com.apple.CoreSimulator.SimDevice.ABC","captureTime":"2026-11-07 13:24:39.8000 -0300","exception":{"type":"EXC_BREAKPOINT","signal":"SIGTRAP"},"faultingThread":0,"threads":[{"frames":[{"imageIndex":0,"symbol":"-[FBSDisplayMonitor x]"}]}],"usedImages":[{"name":"FrontBoardServices"}]}"#;
    let parsed = parse_text(header, payload, "/tmp/SpringBoard.ips");
    assert_eq!(parsed.simulator_udid.as_deref(), Some("ABC"));
    assert_eq!(parsed.report.process_role, CrashProcessRole::System);
    assert_eq!(parsed.report.application_id, None);
    assert_eq!(parsed.report.crashed_thread.unwrap().frames[0].image.as_deref(), Some("FrontBoardServices"));
}

#[test]
fn a_store_app_of_a_physical_iphone_is_an_application_crash() {
    let header = r#"{"bug_type":"309","incident_id":"I-APPSTORE","bundleID":"com.example.store","name":"Store","app_version":"4.2.0","build_version":"812","is_first_party":0,"timestamp":"2026-11-26 09:10:11.00 -0300"}"#;
    let payload = r#"{"pid":321,"procName":"Store","captureTime":"2026-11-26 09:10:11.5000 -0300","bundleInfo":{"CFBundleIdentifier":"com.example.store","CFBundleShortVersionString":"4.2.0","CFBundleVersion":"812"},"exception":{"type":"EXC_BAD_ACCESS","signal":"SIGSEGV","subtype":"KERN_INVALID_ADDRESS at 0x0"},"termination":{"indicator":"Segmentation fault: 11"},"faultingThread":1,"threads":[{"frames":[]},{"name":"main","queue":"com.apple.main-thread","frames":[{"imageIndex":0,"imageOffset":4096,"symbol":"closure #1 in Store.load()","symbolLocation":44}]}],"usedImages":[{"name":"Store"}]}"#;
    let parsed = parse_text(header, payload, "/tmp/Store-2026-11-26-091011.ips");
    assert_eq!(parsed.simulator_udid, None);
    let report = parsed.report;
    assert_eq!(report.process_role, CrashProcessRole::Application);
    assert_eq!(report.application_id.as_deref(), Some("com.example.store"));
    assert_eq!(report.pid, Some(321));
    assert_eq!(report.kind, CrashKind::Signal);
    assert_eq!(report.exception.unwrap().signal.as_deref(), Some("SIGSEGV"));
    assert_eq!(report.application, info("4.2.0", "812"));
    let thread = report.crashed_thread.unwrap();
    assert_eq!(thread.index, Some(1));
    assert_eq!(thread.frames[0].image.as_deref(), Some("Store"));
    assert_eq!(thread.frames[0].symbol.as_deref(), Some("closure #1 in Store.load()"));
}

#[test]
fn not_a_crash_not_a_report_and_a_host_process_are_told_apart() {
    let path = Path::new("/tmp/x.ips");
    let parse = |text: &str| IosCrashReportParser.parse(text.as_bytes(), path, captured_at());
    assert_eq!(parse("not json"), Err(IosCrashReportFailure::NotAReport));
    assert_eq!(
        parse("{\"bug_type\":\"298\"}\n{}"),
        Err(IosCrashReportFailure::NotACrash { bug_type: Some("298".to_owned()) })
    );
    let host = parse(concat!(
        r#"{"bug_type":"309","incident_id":"H"}"#,
        "\n",
        r#"{"pid":1,"procName":"Finder","captureTime":"2026-11-07 13:24:39.8 -0300"}"#
    ));
    assert_eq!(host.unwrap().simulator_udid, None);
}
