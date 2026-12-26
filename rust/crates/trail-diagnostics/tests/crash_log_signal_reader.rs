//! Lines as the iOS Simulator's os_log wrote them.

use std::time::{Duration, UNIX_EPOCH};
use trail_diagnostics::*;

fn read(message: &str) -> Option<CrashLogSignal> {
    let mut entry = LogEntry::new("{\"eventMessage\":\"…\"}", LogSeverity::Error, message);
    entry.process = Some("Example App".into());
    entry.process_id = Some(92810);
    CrashLogSignalReader::new().signal(&entry, UNIX_EPOCH + Duration::from_secs(1_800_000_000))
}

fn frame(name: Option<&str>, url: Option<&str>, line: Option<i64>, column: Option<i64>) -> JavaScriptStackFrame {
    JavaScriptStackFrame::new(name.map(str::to_owned), url.map(str::to_owned), line, column, false)
}

#[test]
fn a_swift_trap_is_swift_fatal_with_its_own_words() {
    let message = "CrashFixtureView.swift:76: Fatal error: TRAIL-CRASH-V1:swift-fatal";
    let signal = read(message).unwrap();
    assert_eq!(signal.kind, CrashKind::SwiftFatal);
    assert_eq!(signal.pid, Some(92810));
    assert_eq!(signal.message.as_deref(), Some(message));
    assert_eq!(signal.source.kind, CrashSourceKind::ProcessLog);
}

#[test]
fn a_release_react_native_fatal_rethrown_as_an_exception_carries_its_stack() {
    let text = "*** Terminating app due to uncaught exception 'RCTFatalException: Unhandled JS Exception: Error: TRAIL-CRASH-V1:js-error', reason: 'ExceptionsManager.reportException raised an exception: Unhandled JS Exception: Error: TRAIL-CRASH-V1:js-error, stack:\nanonymous@141316:25\n'\n*** First throw call stack:\n(\n\t0   CoreFoundation   0x00000001c02896e8 __exceptionPreprocess + 172\n)";
    let signal = read(text).unwrap();
    assert_eq!(signal.kind, CrashKind::ObjcException);
    assert_eq!(signal.javascript_frames, Some(vec![frame(Some("anonymous"), None, Some(141_316), Some(25))]));
}

#[test]
fn javascript_frames_are_read_until_the_first_line_that_is_not_one() {
    let text = "Error: boom, stack:\n\
        onPress@http://localhost:8081/index.bundle?platform=ios:1234:56\n\
        anonymous@141316:25\n\
        at render (App.tsx:12:3)\n\
        at http://localhost:8081/index.bundle:9:1\n\
        forEach@[native code]\n\
        at com.facebook.react.bridge.JavaMethodWrapper.invoke(JavaMethodWrapper.java:372)\n\
        onLater@1:2";
    assert_eq!(
        CrashLogSignalReader::javascript_frames(text),
        Some(vec![
            frame(Some("onPress"), Some("http://localhost:8081/index.bundle?platform=ios"), Some(1_234), Some(56)),
            frame(Some("anonymous"), None, Some(141_316), Some(25)),
            frame(Some("render"), Some("App.tsx"), Some(12), Some(3)),
            frame(None, Some("http://localhost:8081/index.bundle"), Some(9), Some(1)),
            frame(Some("forEach"), None, None, None),
        ])
    );
    assert_eq!(CrashLogSignalReader::javascript_frames("Error: no stack here"), None);
}

#[test]
fn an_uncaught_exception_keeps_its_name_and_message_without_the_throw_stack() {
    let first = "*** Terminating app due to uncaught exception 'TrailSampleCrashException', reason: 'TRAIL-CRASH-V1:objc-exception'";
    let text = format!(
        "{first}\n*** First throw call stack:\n(\n\t0   CoreFoundation   0x0000000180ec97c8 __exceptionPreprocess + 160\n)"
    );
    let signal = read(&text).unwrap();
    assert_eq!(signal.kind, CrashKind::ObjcException);
    assert_eq!(
        signal.exception.and_then(|exception| exception.exception_type).as_deref(),
        Some("TrailSampleCrashException")
    );
    assert_eq!(signal.message.as_deref(), Some(first));
}

#[test]
fn a_react_native_fatal_is_js_fatal() {
    let signal = read("Unhandled JS Exception: Error: TRAIL-CRASH-V1:js-error").unwrap();
    assert_eq!(signal.kind, CrashKind::JsFatal);
}

#[test]
fn an_ordinary_line_is_not_a_signal() {
    assert!(read("TRAIL-CRASH-TRIGGER swift-fatal").is_none());
    assert!(read("Fatal error count: 0").is_none());
}
