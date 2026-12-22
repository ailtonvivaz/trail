use crate::crashes::{CrashException, CrashKind, CrashLogSignal, CrashSource, CrashSourceKind};
use crate::logs::{JavaScriptStackFrame, LogEntry};
use std::time::SystemTime;

/// Recognizes the lines a dying iOS process writes about itself in its own log: a Swift
/// trap, an uncaught Objective-C exception, a React Native fatal. Recognition only; the message is
/// the process's text, cut at the stack it appends, never reworded.
#[derive(Debug, Clone, Copy, Default)]
pub struct CrashLogSignalReader;

impl CrashLogSignalReader {
    /// Swift runtime traps print `<file>:<line>: Fatal error: …` (and the precondition variants).
    const SWIFT_MARKERS: [&'static str; 3] = ["Fatal error: ", "Precondition failed: ", "Assertion failed: "];
    const OBJC_PREFIX: &'static str = "*** Terminating app due to uncaught exception";
    const OBJC_STACK_MARKER: &'static str = "*** First throw call stack";
    const JAVASCRIPT_MARKERS: [&'static str; 3] = ["RCTFatal", "Unhandled JS Exception: ", "Unhandled JS Exception"];
    const MAXIMUM_JAVASCRIPT_FRAMES: usize = 256;

    pub fn new() -> Self {
        Self
    }

    /// The crash signal `entry` carries, or `None` when it is an ordinary line. `date` is when
    /// Trail read it (the clock the death is measured with).
    pub fn signal(&self, entry: &LogEntry, date: SystemTime) -> Option<CrashLogSignal> {
        let text = entry.message.as_str();
        let pid = entry.process_id.and_then(|pid| i32::try_from(pid).ok());
        let source = CrashSource::new(
            CrashSourceKind::ProcessLog,
            entry.process_id.map(|pid| format!("pid {pid}")),
            None,
            Some(entry.raw.clone()),
            date,
            None,
        );
        let signal = |kind, message: String| {
            CrashLogSignal::new(pid, date, kind, source.clone())
                .with_process_name(entry.process.clone())
                .with_message(Some(message))
        };

        if text.contains(Self::OBJC_PREFIX) {
            let message = Self::cut(text, Self::OBJC_STACK_MARKER);
            // React Native's fatal rethrown as an exception carries the JS stack in its reason.
            let frames = Self::javascript_frames(&message);
            let mut objc = signal(CrashKind::ObjcException, message);
            objc.exception = Some(CrashException::new(
                Self::quoted("uncaught exception '", text),
                None,
                None,
                None,
                None,
            ));
            objc.javascript_frames = frames;
            return Some(objc);
        }
        if Self::JAVASCRIPT_MARKERS.iter().any(|marker| text.contains(marker)) {
            let mut fatal = signal(CrashKind::JsFatal, text.to_owned());
            fatal.javascript_frames = Self::javascript_frames(text);
            return Some(fatal);
        }
        if Self::SWIFT_MARKERS.iter().any(|marker| text.contains(marker)) {
            return Some(signal(CrashKind::SwiftFatal, text.to_owned()));
        }
        None
    }

    /// The JavaScript stack React Native appends to a fatal's text (`…, stack:` then one frame a
    /// line), as written: Hermes/JSC `name@url:line:column` (Release: `name@line:column`) and V8
    /// `at name (url:line:column)`. Stops at the first line that is not a frame (the native stack,
    /// Java frames, the end of an exception reason).
    pub fn javascript_frames(text: &str) -> Option<Vec<JavaScriptStackFrame>> {
        let (_, stack) = text.split_once("stack:")?;
        let mut frames = Vec::new();
        for raw in stack.split('\n') {
            let mut line = raw.trim_matches(|character: char| character.is_whitespace() && !is_newline(character));
            // The exception reason that quoted the stack closes with `'`.
            line = line.strip_suffix('\'').unwrap_or(line);
            if line.is_empty() {
                if frames.is_empty() {
                    continue;
                }
                break;
            }
            let Some(frame) = Self::javascript_frame(line) else { break };
            frames.push(frame);
            if frames.len() >= Self::MAXIMUM_JAVASCRIPT_FRAMES {
                break;
            }
        }
        (!frames.is_empty()).then_some(frames)
    }

    /// One stack line, or `None` when it is not a JavaScript frame.
    fn javascript_frame(line: &str) -> Option<JavaScriptStackFrame> {
        let (name, location) = if let Some(body) = line.strip_prefix("at ") {
            match body.strip_suffix(')').and_then(|inner| inner.rsplit_once(" (")) {
                Some((name, location)) => (Some(name), location),
                None => (None, body),
            }
        } else {
            let (name, location) = line.split_once('@')?;
            (Some(name), location)
        };
        let name = name.map(str::to_owned);
        if location == "[native code]" || location == "native" {
            return Some(JavaScriptStackFrame::new(name, None, None, None, false));
        }
        // From the right: column, then line, then the url (absent in a Release bundle).
        let mut parts: Vec<&str> = location.split(':').collect();
        let last_number: i64 = parts.pop()?.parse().ok()?;
        let mut line_number = last_number;
        let mut column = None;
        if let Some(number) = parts.last().and_then(|previous| previous.parse().ok()) {
            parts.pop();
            line_number = number;
            column = Some(last_number);
        }
        let url = parts.join(":");
        if url.contains(' ') || url.contains('(') {
            return None;
        }
        Some(JavaScriptStackFrame::new(name, Some(url), Some(line_number), column, false))
    }

    /// The text before `marker`, trimmed of the whitespace that separated them.
    fn cut(text: &str, marker: &str) -> String {
        match text.split_once(marker) {
            Some((before, _)) => before.trim().to_owned(),
            None => text.to_owned(),
        }
    }

    /// What follows `prefix` up to the next `'`.
    fn quoted(prefix: &str, text: &str) -> Option<String> {
        let (_, after) = text.split_once(prefix)?;
        after.split_once('\'').map(|(quoted, _)| quoted.to_owned())
    }
}

fn is_newline(character: char) -> bool {
    matches!(character, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}')
}
