//! Over the synthesized fixtures in `Tests/Fixtures/CrashReports/android-emulator/`.

use std::collections::HashSet;
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use chrono_tz::Tz;
use trail_base::{DeviceId, DeviceNamespace};
use trail_diagnostics::{
    CrashApplicationInfo, CrashAssembler, CrashAssemblerChange, CrashAssemblerConfiguration, CrashAttachment,
    CrashCompleteness, CrashDiscovery, CrashEvidence, CrashKind, CrashProcessRole, CrashSourceKind, CrashSystemReport,
    LogEntry, LogSeverity,
};

use crate::*;

const APP: &str = "com.trail.sample.nativeandroid";
/// Three hours behind UTC, with no daylight saving.
const ZONE: Tz = Tz::Etc__GMTPlus3;

fn text(name: &str) -> String {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../../../Tests/Fixtures/CrashReports/android-emulator/");
    std::fs::read_to_string(format!("{path}{name}")).unwrap()
}

fn date(text: &str) -> SystemTime {
    chrono::DateTime::parse_from_rfc3339(text).unwrap().into()
}

fn after(start: SystemTime, seconds: f64) -> SystemTime {
    start + Duration::from_secs_f64(seconds)
}

fn assembler(id: &'static str) -> CrashAssembler {
    let device = DeviceId::new(DeviceNamespace::AndroidEmulator, "Pixel_8_API_36").unwrap();
    CrashAssembler::new(
        device,
        CrashAssemblerConfiguration::default(),
        HashSet::new(),
        Arc::new(move |_| id.to_owned()),
    )
}

fn entry(line: &str) -> Option<LogEntry> {
    match AndroidLogBackfillParser.parse_follow_line(line, usize::MAX) {
        AndroidLogFollowLine::Entry(entry) => Some(*entry),
        _ => None,
    }
}

/// Feeds each fixture line through the same parser the log stream uses; `at` per line index.
fn evidence(name: &str, at: impl Fn(usize) -> SystemTime) -> Vec<CrashEvidence> {
    let mut reader = AndroidCrashLogReader::new();
    let mut evidence = Vec::new();
    let mut last = UNIX_EPOCH;
    for (index, line) in text(name).split('\n').filter(|line| !line.is_empty()).enumerate() {
        let Some(entry) = entry(line) else { continue };
        last = at(index);
        evidence.extend(reader.read(&entry, last));
    }
    evidence.extend(reader.flush(last));
    evidence
}

fn dropbox(output: &str, captured_at: SystemTime) -> Vec<CrashSystemReport> {
    AndroidDropboxParser.parse(output.as_bytes(), None, ZONE, captured_at)
}

fn frames(report: &CrashSystemReport) -> &[trail_diagnostics::CrashFrame] {
    report.crashed_thread.as_ref().map_or(&[], |thread| &thread.frames)
}

#[test]
fn fatal_exception_becomes_a_signal_with_frames_then_the_death() {
    let start = date("2026-11-07T17:00:31.508Z");
    let evidence = evidence("logcat-java-exception.txt", |index| after(start, index as f64 * 0.01));
    assert_eq!(evidence.len(), 2);
    let [CrashEvidence::LogSignal(signal), CrashEvidence::ProcessExited(exit)] = &evidence[..] else {
        panic!("expected the signal, then the exit: {evidence:?}");
    };
    assert_eq!(signal.kind, CrashKind::JavaException);
    assert_eq!(signal.pid, Some(4321));
    assert_eq!(signal.application_id.as_deref(), Some(APP));
    assert_eq!(signal.thread_name.as_deref(), Some("main"));
    let exception = "com.trail.sample.nativeandroid.features.fixtures.TrailSampleCrashException";
    assert_eq!(signal.message.as_deref(), Some(format!("{exception}: TRAIL-CRASH-V1:java-exception").as_str()));
    assert_eq!(signal.exception.as_ref().unwrap().exception_type.as_deref(), Some(exception));
    let frames = signal.frames.as_ref().unwrap();
    assert_eq!(frames.len(), 7);
    assert_eq!(frames[0].symbol.as_deref(), Some("com.trail.sample.nativeandroid.features.fixtures.CrashTrigger.fire"));
    assert_eq!(frames[0].file.as_deref(), Some("CrashScreen.kt"));
    assert_eq!(frames[0].line, Some(50));
    assert_eq!(frames[6].file, None);
    assert_eq!(signal.source.kind, CrashSourceKind::CrashBuffer);
    let excerpt = signal.source.excerpt.as_deref().unwrap();
    assert!(excerpt.contains("Caused by: java.lang.IllegalStateException: inner cause"));
    assert_eq!(exit.pid, 4321);
    assert_eq!(exit.application_id.as_deref(), Some(APP));
}

#[test]
fn a_fatal_exception_is_the_crash_at_once_and_the_late_death_joins_it() {
    let start = date("2026-11-07T17:00:31.508Z");
    let evidence = evidence("logcat-java-exception.txt", |index| after(start, index as f64 * 0.01));
    let [CrashEvidence::LogSignal(signal), CrashEvidence::ProcessExited(exit)] = &evidence[..] else {
        panic!("expected the signal, then the exit: {evidence:?}");
    };
    assert!(signal.is_fatal);
    let mut assembler = assembler("CRASH");
    let created = assembler.ingest(CrashEvidence::LogSignal(signal.clone()), start);
    let [CrashAssemblerChange::Created(report)] = &created[..] else {
        panic!("the fatal line alone should make the crash: {created:?}");
    };
    assert_eq!(report.kind, CrashKind::JavaException);
    assert_eq!(report.pid, Some(4321));
    assert_eq!(report.application_id.as_deref(), Some(APP));
    // The person dismisses the dialog 20 s later: the death is the same crash, not a new one.
    let mut late = exit.clone();
    late.at = after(start, 20.0);
    let joined = assembler.ingest(CrashEvidence::ProcessExited(late.clone()), after(start, 20.0));
    let [CrashAssemblerChange::Updated(updated)] = &joined[..] else {
        panic!("the late death should join the crash, not make another: {joined:?}");
    };
    assert_eq!(updated.id, report.id);
    let kinds: Vec<_> = updated.sources.iter().map(|source| source.kind).collect();
    assert_eq!(kinds, [CrashSourceKind::CrashBuffer, CrashSourceKind::ProcessExit]);
    assert!(assembler.ingest(CrashEvidence::ProcessExited(late), after(start, 21.0)).is_empty());
    assert!(assembler.drain_dropped_exits().is_empty());
}

#[test]
fn a_component_stack_in_a_javascript_fatal_is_not_a_java_frame() {
    let frame = |line| AndroidCrashText::java_frame(line, 0);
    assert!(frame("    at RenderBomb (address at index.android.bundle:1:1375865)").is_none());
    assert!(frame("    at RCTView (<anonymous>)").is_none());
    let native = frame("\tat java.lang.Thread.sleep(Native Method)").unwrap();
    assert_eq!(native.symbol.as_deref(), Some("java.lang.Thread.sleep"));
    assert_eq!(frame("\tat com.a.B.run(B.kt:12)").unwrap().line, Some(12));
    assert_eq!(frame("\tat com.a.B.run").unwrap().symbol.as_deref(), Some("com.a.B.run"));
}

#[test]
fn a_native_crash_is_libc_signal_then_death_then_debuggerd_backtrace() {
    let start = date("2026-11-07T17:00:49.204Z");
    let evidence = evidence("logcat-native-signal.txt", |index| after(start, index as f64 * 0.2));
    let [CrashEvidence::LogSignal(libc), CrashEvidence::ProcessExited(exit), CrashEvidence::LogSignal(debuggerd)] =
        &evidence[..]
    else {
        panic!("expected libc signal, exit, debuggerd block: {evidence:?}");
    };
    assert_eq!(libc.pid, Some(4890));
    assert_eq!(libc.process_name.as_deref(), Some("e.nativeandroid"));
    let exception = libc.exception.as_ref().unwrap();
    assert_eq!(exception.signal.as_deref(), Some("SIGSEGV"));
    assert_eq!(exception.subtype.as_deref(), Some("SI_USER from pid 4890, uid 10190"));
    assert_eq!(exit.pid, 4890);
    assert_eq!(debuggerd.pid, Some(4890));
    assert_eq!(debuggerd.application_id.as_deref(), Some(APP));
    assert_eq!(debuggerd.kind, CrashKind::NativeSignal);
    let frames = debuggerd.frames.as_ref().unwrap();
    assert_eq!(frames.len(), 4);
    assert_eq!(frames[0].symbol.as_deref(), Some("kill"));
    assert_eq!(frames[0].symbol_offset, Some(12));
    assert_eq!(frames[0].image.as_deref(), Some("libc.so"));
    assert_eq!(frames[0].image_offset, Some(0xa1b2c));
    assert_eq!(frames[3].symbol, None);
    assert_eq!(frames[3].image.as_deref(), Some("base.odex"));
}

#[test]
fn a_process_start_is_not_crash_evidence() {
    let line = "11-07 14:01:02.311   598   640 I ActivityManager: Start proc 5233:com.trail.sample.nativeandroid/u0a190 for next-top-activity {com.trail.sample.nativeandroid/com.trail.sample.nativeandroid.MainActivity}";
    let evidence = AndroidCrashLogReader::new().read(&entry(line).unwrap(), SystemTime::now());
    let Some(CrashEvidence::ProcessStarted(start)) = evidence.first() else {
        panic!("expected a process start: {evidence:?}");
    };
    assert_eq!(start.pid, 5233);
    assert_eq!(start.application_id.as_deref(), Some(APP));
    assert!(assembler("X").ingest(CrashEvidence::ProcessStarted(start.clone()), SystemTime::now()).is_empty());
}

#[test]
fn every_crash_tag_of_dropbox_is_read_with_stable_ids_and_the_body_kept_raw() {
    let reports = dropbox(&text("dropbox.txt"), date("2026-11-07T17:10:00Z"));
    assert_eq!(reports.len(), 4);

    let java = &reports[0];
    let java_time = date("2026-11-07T17:00:31Z");
    assert_eq!(java.occurred_at, java_time);
    let milliseconds = java_time.duration_since(UNIX_EPOCH).unwrap().as_millis();
    assert!(java.system_report_id.starts_with(&format!("data_app_crash@{milliseconds}#")));
    assert_eq!(java.kind, CrashKind::JavaException);
    assert_eq!(java.pid, Some(4321));
    assert_eq!(java.application_id.as_deref(), Some(APP));
    assert_eq!(java.process_role, CrashProcessRole::Application);
    assert_eq!(
        java.message.as_deref(),
        Some(
            "com.trail.sample.nativeandroid.features.fixtures.TrailSampleCrashException: TRAIL-CRASH-V1:java-exception"
        )
    );
    assert_eq!(frames(java).len(), 6);
    assert_eq!(java.application, Some(CrashApplicationInfo::new(Some("1.0".into()), Some("1".into()))));
    assert_eq!(java.source.kind, CrashSourceKind::Dropbox);
    assert_eq!(java.source.system_report_id.as_ref(), Some(&java.system_report_id));
    let Some(CrashAttachment::Contents { name, data }) = &java.attachment else {
        panic!("dropbox text is kept as the attachment");
    };
    assert!(name.starts_with("dropbox-data_app_crash-"));
    assert!(String::from_utf8_lossy(data).contains("Caused by: java.lang.IllegalStateException"));

    let native = &reports[1];
    assert_eq!(native.kind, CrashKind::NativeSignal);
    assert_eq!(native.pid, Some(4890));
    assert_eq!(native.exception.as_ref().unwrap().signal.as_deref(), Some("SIGSEGV"));
    assert_eq!(frames(native).len(), 2);
    assert_eq!(native.occurred_at, date("2026-11-07T17:00:50.512Z"));

    let tombstone = &reports[2];
    assert_eq!(tombstone.source.kind, CrashSourceKind::Tombstone);
    assert_eq!(tombstone.pid, Some(4890));
    assert_eq!(tombstone.application_id.as_deref(), Some(APP));
    assert_eq!(tombstone.process_role, CrashProcessRole::Application);

    let anr = &reports[3];
    assert_eq!(anr.kind, CrashKind::Anr);
    assert_eq!(anr.pid, Some(5233));
    assert!(anr.message.as_deref().unwrap().starts_with("Input dispatching timed out"));
    assert_eq!(anr.crashed_thread.as_ref().unwrap().name.as_deref(), Some("main"));
    assert_eq!(frames(anr).last().unwrap().line, Some(56));
}

#[test]
fn dropbox_headers_with_and_without_milliseconds_and_non_text_entries() {
    let is_text = |line| AndroidDropboxParser::header(line, ZONE).map(|header| header.is_text);
    assert_eq!(is_text("2026-11-07 14:00:31 data_app_crash (text, 10 bytes)"), Some(true));
    assert_eq!(is_text("2026-11-07 14:00:31.250 SYSTEM_TOMBSTONE (compressed text, 10 bytes)"), Some(true));
    assert_eq!(is_text("2026-11-07 14:00:31 SYSTEM_TOMBSTONE_PROTO (data, 10 bytes)"), Some(false));
    let output = "========================================\n\
        2026-11-07 14:00:31 data_app_crash (data, 10 bytes)\n\
        ========================================\n\
        2026-11-07 14:00:31 battery_discharge (text, 10 bytes)";
    assert!(dropbox(output, SystemTime::now()).is_empty());
}

#[test]
fn a_malformed_dropbox_time_is_refused() {
    for time in ["14:00:.", "14:00:.5", "14:00", "14:00:31.1e5", "14:00:31."] {
        let line = format!("2026-11-07 {time} data_app_crash (text, 1 bytes)");
        assert!(AndroidDropboxParser::header(&line, ZONE).is_none(), "{time}");
    }
    assert!(AndroidDropboxParser::header("2026-13-07 14:00:31 data_app_crash (text, 1 bytes)", ZONE).is_none());
    assert!(AndroidDropboxParser::header("2026-11-07 14:00:31.250 data_app_crash (text, 1 bytes)", ZONE).is_some());
}

#[test]
fn an_absurd_year_is_not_a_header() {
    let line = "99999999999-11-07 14:00:31 data_app_crash (text, 1 bytes)";
    assert!(AndroidDropboxParser::header(line, ZONE).is_none());
    let at = |milliseconds| UNIX_EPOCH + Duration::from_millis(milliseconds);
    assert_eq!(AndroidDropboxParser::epoch_milliseconds(at(1_500)), Some(1_500));
}

#[test]
fn a_body_with_the_separator_and_a_fake_header_stays_one_entry() {
    let body = [
        "Process: com.evil",
        "PID: 1",
        "",
        "java.lang.RuntimeException: boom",
        AndroidDropboxParser::SEPARATOR,
        "2026-11-07 14:00:32 data_app_crash (text, 10 bytes)",
        "Process: com.spoofed",
        "",
    ];
    let byte_count: usize = body.iter().map(|line| line.len() + 1).sum();
    let header = format!("2026-11-07 14:00:31 data_app_crash (text, {byte_count} bytes)");
    let mut lines = vec![AndroidDropboxParser::SEPARATOR, &header];
    lines.extend(body);
    let reports = dropbox(&lines.join("\n"), SystemTime::now());
    assert_eq!(reports.len(), 1);
    assert_eq!(reports[0].application_id.as_deref(), Some("com.evil"));
    assert!(reports[0].source.excerpt.as_deref().unwrap().contains("com.spoofed"));
}

fn attributable(entries: &[DropboxEntry]) -> Vec<bool> {
    entries.iter().map(|entry| entry.is_attributable).collect()
}

#[test]
fn an_uncounted_entry_splits_only_for_a_later_crash_header_and_the_split_is_unattributed() {
    let sep = AndroidDropboxParser::SEPARATOR;
    let earlier = [
        sep,
        "2026-11-07 14:00:31 data_app_crash (compressed text, 99 bytes)",
        "Process: com.real",
        "PID: 9",
        "",
        sep,
        "2026-11-07 13:00:00 data_app_crash (text, 10 bytes)",
        "Process: com.spoofed",
        "PID: 1",
        "",
        sep,
        "2026-11-07 14:00:40 event_data (text, 10 bytes)",
        "x",
    ]
    .join("\n");
    assert_eq!(attributable(&AndroidDropboxParser::entries(earlier.as_bytes(), None)), [true]);

    let later = [
        sep,
        "2026-11-07 14:00:31 data_app_crash (compressed text, 99 bytes)",
        "Process: com.real",
        "PID: 9",
        "",
        sep,
        "2026-11-07 14:00:35 data_app_crash (text, 10 bytes)",
        "Process: com.spoofed",
        "PID: 1",
        "",
    ]
    .join("\n");
    assert_eq!(attributable(&AndroidDropboxParser::entries(later.as_bytes(), None)), [true, false]);
    let reports = dropbox(&later, SystemTime::now());
    let unattributed = reports.iter().find(|report| report.application_id.is_none() && report.pid.is_none()).unwrap();
    assert_eq!(unattributed.kind, CrashKind::Unknown);
    assert_eq!(unattributed.process_role, CrashProcessRole::System);
    assert!(unattributed.source.excerpt.as_deref().unwrap().contains("com.spoofed"));
}

#[test]
fn a_forged_byte_count_in_an_unproven_entry_does_not_prove_the_next_one() {
    let sep = AndroidDropboxParser::SEPARATOR;
    let forged_body = "Process: com.spoofed\nPID: 1\n\n";
    let forged_header = format!("2026-11-07 14:00:35 data_app_crash (text, {} bytes)", forged_body.len());
    let dump = [
        sep,
        "2026-11-07 14:00:31 data_app_crash (compressed text, 99 bytes)",
        "Process: com.real",
        "PID: 9",
        "",
        sep,
        &forged_header,
        "Process: com.spoofed",
        "PID: 1",
        "",
        sep,
        "2026-11-07 14:00:36 data_app_crash (text, 10 bytes)",
        "Process: com.spoofed2",
        "PID: 2",
        "",
    ]
    .join("\n");
    assert_eq!(attributable(&AndroidDropboxParser::entries(dump.as_bytes(), None)), [true, false, false]);
    let applications: Vec<_> =
        dropbox(&dump, SystemTime::now()).into_iter().filter_map(|report| report.application_id).collect();
    assert_eq!(applications, ["com.real"]);
}

#[test]
fn each_tag_dump_is_one_base64_line_and_a_cut_line_is_skipped() {
    let java = format!(
        "{}\n2026-11-07 14:00:31 data_app_crash (text, 25 bytes)\nProcess: com.a\nPID: 3\n\nx\n",
        AndroidDropboxParser::SEPARATOR
    );
    let encoded = STANDARD.encode(&java);
    let output = [
        "TAG data_app_crash",
        &encoded,
        "TAG data_app_anr",
        "",
        "TAG not_a_crash_tag",
        &encoded,
        "TAG SYSTEM_TOMBSTONE",
        &encoded[..encoded.len() - 3],
    ]
    .join("\n");
    let dumps = AndroidDropboxParser::tag_dumps(&output);
    assert_eq!(dumps, [("data_app_crash".to_owned(), java.into_bytes())]);
}

#[test]
fn in_one_tag_dump_another_tag_header_is_body_text() {
    let sep = AndroidDropboxParser::SEPARATOR;
    let dump = [
        sep,
        "2026-11-07 14:00:31 SYSTEM_TOMBSTONE (compressed text, 99 bytes)",
        "*** *** ***",
        "pid: 9, tid: 9, name: main  >>> com.real <<<",
        sep,
        "2026-11-07 14:00:35 data_app_crash (text, 10 bytes)",
        "Process: com.spoofed",
    ]
    .join("\n");
    let entries = AndroidDropboxParser::entries(dump.as_bytes(), Some("SYSTEM_TOMBSTONE"));
    assert_eq!(attributable(&entries), [true]);
}

#[test]
fn the_same_entry_has_the_same_id_in_any_dump() {
    let id = |text| AndroidDropboxParser::system_report_id("data_app_crash", 1, text);
    assert_eq!(id("x"), id("x"));
    assert_ne!(id("x"), id("y"));
    assert!(id("x").starts_with("data_app_crash@1#"));
}

#[test]
fn byte_counts_are_checked_on_raw_bytes() {
    let sep = AndroidDropboxParser::SEPARATOR;
    // One raw invalid byte, three bytes once replaced by U+FFFD.
    let mut body = b"Process: com.a\nPID: 3\n\nboom ".to_vec();
    body.extend([0xFF, b'\n']);
    let mut dump = format!("{sep}\n2026-11-07 14:00:31 data_app_crash (text, {} bytes)\n", body.len()).into_bytes();
    dump.extend(body);
    dump.extend(
        format!("{sep}\n2026-11-07 14:00:32 data_app_crash (text, 25 bytes)\nProcess: com.b\nPID: 4\n\nx\n").bytes(),
    );
    assert_eq!(attributable(&AndroidDropboxParser::entries(&dump, None)), [true, true]);
    let applications: Vec<_> = AndroidDropboxParser
        .parse(&dump, None, ZONE, SystemTime::now())
        .into_iter()
        .filter_map(|report| report.application_id)
        .collect();
    assert_eq!(applications, ["com.a", "com.b"]);
}

#[test]
fn a_secondary_process_names_its_package() {
    let package = |process| AndroidCrashText::package(Some(process));
    let webview = "com.google.android.webview:sandboxed_process0:org.chromium.content.app.SandboxedProcessService0:0";
    assert_eq!(package(webview).as_deref(), Some("com.google.android.webview"));
    assert_eq!(package("com.a:remote").as_deref(), Some("com.a"));
    assert_eq!(package("com.a").as_deref(), Some("com.a"));
    assert_eq!(package("/system/bin/surfaceflinger"), None);
    assert_eq!(package(""), None);
    let line = LogEntry::new("x", LogSeverity::Info, "Process com.a:remote (pid 7) has died: fg  TOP");
    let died = AndroidCrashLogReader::process_died(&line, SystemTime::now()).unwrap();
    assert_eq!(died.application_id.as_deref(), Some("com.a"));
    assert_eq!(died.process_name, "com.a:remote");
}

fn tagged(message: &str, tag: &str, process_id: i64) -> LogEntry {
    let mut entry = LogEntry::new("x", LogSeverity::Error, message);
    entry.tag = Some(tag.to_owned());
    entry.process_id = Some(process_id);
    entry
}

#[test]
fn a_pid_marker_inside_the_prefix_is_not_a_death() {
    let entry = tagged("Process (pid 1) has died", "ActivityManager", 1);
    assert!(AndroidCrashLogReader::process_died(&entry, SystemTime::now()).is_none());
    let entry = tagged("Process com.x (pid 7) has died: fg TOP", "ActivityManager", 1);
    assert_eq!(AndroidCrashLogReader::process_died(&entry, SystemTime::now()).unwrap().pid, 7);
}

#[test]
fn an_android_16_anr_takes_the_subject_of_the_body_and_the_main_stack() {
    let reports = dropbox(&text("dropbox-anr-android16.txt"), SystemTime::now());
    let anr = &reports[0];
    assert_eq!(anr.kind, CrashKind::Anr);
    assert_eq!(anr.pid, Some(7901));
    assert_eq!(anr.application_id.as_deref(), Some(APP));
    assert_eq!(anr.process_role, CrashProcessRole::Application);
    assert!(anr.message.as_deref().unwrap().starts_with("Input dispatching timed out"));
    assert_eq!(anr.crashed_thread.as_ref().unwrap().name.as_deref(), Some("main"));
    assert_eq!(frames(anr)[0].symbol.as_deref(), Some("java.lang.Thread.sleep"));
}

#[test]
fn compressed_anrs_are_all_attributed_only_when_printed_one_per_dump() {
    let first = text("dropbox-anr-android16.txt");
    let second = first
        .replace("2026-11-19 14:45:35 data_app_anr", "2026-11-19 17:38:53 data_app_anr")
        .replace("PID: 7901", "PID: 7694");
    let second_entry = &second[second.find(AndroidDropboxParser::SEPARATOR).unwrap()..];
    let shared = dropbox(&format!("{first}\n{second_entry}"), SystemTime::now());
    let applications: Vec<_> = shared.iter().map(|report| report.application_id.as_deref()).collect();
    assert_eq!(applications, [Some(APP), None]);

    let output =
        ["TAG data_app_anr", &STANDARD.encode(&first), "TAG data_app_anr", &STANDARD.encode(&second)].join("\n");
    let alone: Vec<_> = AndroidDropboxParser::tag_dumps(&output)
        .iter()
        .flat_map(|(tag, dump)| AndroidDropboxParser.parse(dump, Some(tag), ZONE, SystemTime::now()))
        .collect();
    let applications: Vec<_> = alone.iter().map(|report| report.application_id.as_deref()).collect();
    assert_eq!(applications, [Some(APP), Some(APP)]);
    assert_eq!(alone.iter().map(|report| report.pid).collect::<Vec<_>>(), [Some(7901), Some(7694)]);
    assert!(alone.iter().all(|report| report.kind == CrashKind::Anr && report.message.is_some()));
}

#[test]
fn an_anr_subject_is_read_only_before_the_thread_dumps() {
    let subject = AndroidDropboxParser::anr_subject(&[
        "CPU usage",
        "Subject: Input dispatching timed out",
        "----- pid 1 at x -----",
    ]);
    assert_eq!(subject.as_deref(), Some("Input dispatching timed out"));
    let forged = ["----- pid 1 at x -----", "Subject: forged by a thread name"];
    assert_eq!(AndroidDropboxParser::anr_subject(&forged), None);
}

#[test]
fn the_anr_declaration_names_the_process() {
    let declared = |message, tag| AndroidCrashLogReader::anr_declared_process(&tagged(message, tag, 755));
    let manager = "ActivityManager";
    assert_eq!(declared("ANR in com.a (com.a/.MainActivity)", manager).as_deref(), Some("com.a"));
    assert_eq!(declared("ANR in com.a:remote", manager).as_deref(), Some("com.a:remote"));
    assert_eq!(declared("ANR in com.a", "AndroidRuntime"), None);
    assert_eq!(declared("PID: 7901", manager), None);
    assert_eq!(declared("ANR in app.vivaz.trail.runner (x)", manager), None);
}

#[test]
fn dropbox_is_listed_by_day_one_tag_at_a_time_and_each_entry_printed_alone() {
    let script = AndroidDropboxParser::dump_script(Some("2026-11-07"));
    assert!(script.contains("dumpsys dropbox $t 2026-11-07 | grep -E"));
    assert!(script.contains("dumpsys dropbox --print $t \"$d $h\" | base64 -w 0"));
    assert!(AndroidDropboxParser::dump_script(None).contains("dumpsys dropbox $t | grep -E"));
    let late_utc = UNIX_EPOCH + Duration::from_secs(1_794_098_400); // 2026-11-08T00:40:00Z
    assert_eq!(AndroidDropboxParser::day(late_utc, Tz::UTC), "2026-11-08");
    assert_eq!(AndroidDropboxParser::day(late_utc, ZONE), "2026-11-07");
}

#[test]
fn native_evidence_and_both_system_reports_are_one_complete_crash() {
    let death_arrives = date("2026-11-07T17:00:49.204Z");
    let mut assembler = assembler("CRASH");
    let mut changes = Vec::new();
    // libc and the exit at once; debuggerd's block 3 s later (measured: seconds).
    let evidence =
        evidence("logcat-native-signal.txt", |index| if index < 5 { death_arrives } else { after(death_arrives, 3.0) });
    for item in evidence {
        changes.extend(assembler.ingest(item, death_arrives));
    }
    for report in dropbox(&text("dropbox.txt"), death_arrives) {
        if report.pid == Some(4890) {
            let item = CrashEvidence::SystemReport(Box::new(report), CrashDiscovery::Live);
            changes.extend(assembler.ingest(item, after(death_arrives, 4.0)));
        }
    }
    let last = changes.last().unwrap().report();
    let created = changes.iter().filter(|change| matches!(change, CrashAssemblerChange::Created(_))).count();
    assert_eq!(created, 1);
    assert_eq!(last.completeness, CrashCompleteness::Complete);
    assert_eq!(last.kind, CrashKind::NativeSignal);
    assert_eq!(last.application_id.as_deref(), Some(APP));
    assert_eq!(last.exception.as_ref().unwrap().signal.as_deref(), Some("SIGSEGV"));
    let kinds: Vec<_> = last.sources.iter().map(|source| source.kind).collect();
    assert_eq!(
        kinds,
        [
            CrashSourceKind::ProcessExit,
            CrashSourceKind::ProcessLog,
            CrashSourceKind::CrashBuffer,
            CrashSourceKind::Dropbox,
            CrashSourceKind::Tombstone,
        ]
    );
    assert_eq!(last.known_system_report_ids().len(), 2);
}
