//! Turns the device's crash-related log lines into crash evidence. Lines come from one
//! `logcat -v threadtime -b crash -b main -b system` stream filtered to the tags below and parsed
//! by [`crate::AndroidLogBackfillParser`].
//!
//! `FATAL EXCEPTION` and debuggerd's report span many lines, all with the same logger pid and tag;
//! a block ends when another line arrives or the caller flushes (the stream went quiet).

use std::time::SystemTime;

use trail_diagnostics::{
    CrashEvidence, CrashException, CrashFrame, CrashKind, CrashLogSignal, CrashLogSignalReader, CrashProcessExit,
    CrashProcessStart, CrashSource, CrashSourceKind, LogEntry,
};

use super::android_crash_text::{AndroidCrashText, leading_number};
use crate::text::trim_blanks;

#[derive(Debug, Clone)]
struct Block {
    tag: String,
    logger_pid: Option<i64>,
    entries: Vec<LogEntry>,
}

#[derive(Debug, Clone, Default)]
pub struct AndroidCrashLogReader {
    open: Option<Block>,
}

impl AndroidCrashLogReader {
    pub const RUNTIME_TAG: &'static str = "AndroidRuntime";
    pub const DEBUGGERD_TAG: &'static str = "DEBUG";
    pub const LIBC_TAG: &'static str = "libc";
    pub const ACTIVITY_MANAGER_TAG: &'static str = "ActivityManager";
    /// `-s` filter for logcat: only these tags at these levels leave the device.
    pub const LOGCAT_FILTER: [&'static str; 4] =
        ["AndroidRuntime:E", "libc:F", "DEBUG:F", "ActivityManager:I"];
    /// Trail's own Android helper (Runner, accessibility/camera helpers): the Runtime force-stops
    /// and restarts it by itself, so its deaths are never the user's crashes.
    pub const TRAIL_HELPER_PREFIX: &'static str = "app.vivaz.trail.";

    pub fn new() -> Self {
        Self::default()
    }

    pub fn is_trail_helper(evidence: &CrashEvidence) -> bool {
        let name = match evidence {
            CrashEvidence::ProcessStarted(start) => {
                Some(start.application_id.as_ref().unwrap_or(&start.process_name))
            }
            CrashEvidence::ProcessEnded(exit) | CrashEvidence::ProcessExited(exit) => {
                Some(exit.application_id.as_ref().unwrap_or(&exit.process_name))
            }
            CrashEvidence::LogSignal(signal) => signal.application_id.as_ref().or(signal.process_name.as_ref()),
            CrashEvidence::SystemReport(report, _) => {
                Some(report.application_id.as_ref().unwrap_or(&report.process_name))
            }
        };
        name.is_some_and(|name| name.starts_with(Self::TRAIL_HELPER_PREFIX))
    }

    pub fn read(&mut self, entry: &LogEntry, date: SystemTime) -> Vec<CrashEvidence> {
        let mut evidence = self.read_all(entry, date);
        evidence.retain(|evidence| !Self::is_trail_helper(evidence));
        evidence
    }

    fn read_all(&mut self, entry: &LogEntry, date: SystemTime) -> Vec<CrashEvidence> {
        if let Some(block) = self.open.as_mut().filter(|block| Self::continues(block, entry)) {
            block.entries.push(entry.clone());
            return Vec::new();
        }
        let mut evidence = self.flush(date);
        let tag = entry.tag.as_deref().unwrap_or("");
        let opens_block = (tag == Self::RUNTIME_TAG && entry.message.starts_with("FATAL EXCEPTION"))
            || (tag == Self::DEBUGGERD_TAG && entry.message.contains("*** *** ***"));
        if opens_block {
            self.open =
                Some(Block { tag: tag.to_owned(), logger_pid: entry.process_id, entries: vec![entry.clone()] });
        } else if tag == Self::LIBC_TAG && entry.message.starts_with("Fatal signal") {
            evidence.extend(Self::fatal_signal(entry, date).map(CrashEvidence::LogSignal));
        } else if tag == Self::ACTIVITY_MANAGER_TAG {
            if let Some(exit) = Self::process_died(entry, date) {
                evidence.push(CrashEvidence::ProcessExited(exit));
            } else if let Some(start) = Self::process_started(entry, date) {
                evidence.push(CrashEvidence::ProcessStarted(start));
            }
        }
        evidence
    }

    /// Closes the block in progress, if any.
    pub fn flush(&mut self, date: SystemTime) -> Vec<CrashEvidence> {
        let Some(block) = self.open.take() else { return Vec::new() };
        let signal = match block.tag.as_str() {
            Self::RUNTIME_TAG => Self::java_exception(&block.entries, date),
            Self::DEBUGGERD_TAG => Self::debuggerd_report(&block.entries, date),
            _ => None,
        };
        signal
            .map(CrashEvidence::LogSignal)
            .into_iter()
            .filter(|evidence| !Self::is_trail_helper(evidence))
            .collect()
    }

    fn continues(block: &Block, entry: &LogEntry) -> bool {
        // A continuation line without the threadtime prefix belongs to the block in progress.
        let Some(tag) = entry.tag.as_deref() else { return true };
        if tag != block.tag || entry.process_id != block.logger_pid {
            return false;
        }
        match tag {
            Self::RUNTIME_TAG => !entry.message.starts_with("FATAL EXCEPTION"),
            Self::DEBUGGERD_TAG => !entry.message.contains("*** *** ***"),
            _ => false,
        }
    }

    fn raw(entries: &[LogEntry]) -> String {
        entries.iter().map(|entry| entry.raw.as_str()).collect::<Vec<_>>().join("\n")
    }

    /// `FATAL EXCEPTION: <thread>`, `Process: <pkg>, PID: <n>`, the exception line, `at …` frames.
    pub fn java_exception(entries: &[LogEntry], date: SystemTime) -> Option<CrashLogSignal> {
        let first = entries.first()?;
        let thread = AndroidCrashText::value("FATAL EXCEPTION", &first.message).map(str::to_owned);
        let mut process_name: Option<String> = None;
        let mut pid = first.process_id.and_then(|pid| i32::try_from(pid).ok());
        let mut exception_line: Option<&str> = None;
        let mut frames: Vec<CrashFrame> = Vec::new();
        let mut in_cause = false;
        for entry in &entries[1..] {
            let line = entry.message.as_str();
            if let Some(process) = AndroidCrashText::value("Process", line) {
                let parts: Vec<&str> = process.split(", PID: ").collect();
                process_name = parts.first().map(|name| (*name).to_owned());
                if let [_, number] = parts[..]
                    && let Ok(value) = trim_blanks(number).parse()
                {
                    pid = Some(value);
                }
                continue;
            }
            if line.starts_with("Caused by:") {
                in_cause = true;
                continue;
            }
            if let Some(frame) = AndroidCrashText::java_frame(line, frames.len() as i64) {
                if !in_cause {
                    frames.push(frame);
                }
                continue;
            }
            if exception_line.is_none() && !trim_blanks(line).is_empty() && !in_cause {
                exception_line = Some(line);
            }
        }
        let exception_type = exception_line.and_then(AndroidCrashText::exception_type);
        let is_javascript = AndroidCrashText::is_javascript_fatal(exception_type.as_deref());
        let kind = if is_javascript { CrashKind::JsFatal } else { CrashKind::JavaException };
        let source = CrashSource::new(
            CrashSourceKind::CrashBuffer,
            pid.map(|pid| format!("pid {pid}")),
            None,
            Some(Self::raw(entries)),
            date,
            None,
        );
        let mut signal = CrashLogSignal::new(pid, date, kind, source);
        signal.application_id = AndroidCrashText::package(process_name.as_deref());
        signal.process_name = process_name;
        signal.message = exception_line.map(str::to_owned);
        signal.exception = Some(CrashException::new(exception_type, None, None, None, None));
        signal.frames = Some(frames);
        signal.thread_name = thread;
        // `JavascriptException`'s message ends in `, stack:` and the JS frames, one a line.
        signal.javascript_frames = is_javascript
            .then(|| {
                let rest: Vec<&str> = entries[1..].iter().map(|entry| entry.message.as_str()).collect();
                CrashLogSignalReader::javascript_frames(&rest.join("\n"))
            })
            .flatten();
        // `FATAL EXCEPTION` is the uncaught-exception handler: the process ends after it, though
        // only once a "keeps stopping" dialog is gone.
        signal.is_fatal = pid.is_some();
        Some(signal.normalized())
    }

    /// debuggerd's block: the crashed process (`pid: …  >>> pkg <<<`), signal, abort message,
    /// cause and backtrace. The logger pid is crash_dump's, not the app's.
    pub fn debuggerd_report(entries: &[LogEntry], date: SystemTime) -> Option<CrashLogSignal> {
        let messages: Vec<&str> = entries.iter().map(|entry| entry.message.as_str()).collect();
        let native = AndroidNativeCrashText::new(&messages);
        let pid = native.pid?;
        let source = CrashSource::new(
            CrashSourceKind::CrashBuffer,
            Some(format!("pid {pid}")),
            None,
            Some(Self::raw(entries)),
            date,
            None,
        );
        let mut signal = CrashLogSignal::new(Some(pid), date, CrashKind::NativeSignal, source);
        signal.application_id = AndroidCrashText::package(native.process.as_deref());
        signal.process_name = native.process;
        signal.message = native.abort_message;
        signal.exception = Some(native.exception);
        signal.frames = Some(native.frames);
        Some(signal.normalized())
    }

    /// `Fatal signal 11 (SIGSEGV), code 1 (SEGV_MAPERR), … in tid N (name), pid N (name)`: libc
    /// writes it from the dying process itself, before debuggerd.
    pub fn fatal_signal(entry: &LogEntry, date: SystemTime) -> Option<CrashLogSignal> {
        let text = entry.message.as_str();
        let mut pid = entry.process_id.and_then(|pid| i32::try_from(pid).ok());
        let mut name = None;
        if let Some((_, rest)) = text.rsplit_once(", pid ") {
            if let Ok(value) = leading_number(rest).parse() {
                pid = Some(value);
            }
            name = rest.find('(').and_then(|open| rest[open + 1..].split_once(')')).map(|(name, _)| name.to_owned());
        }
        let pid = pid?;
        let (signal_name, code) = match AndroidCrashText::signal(text) {
            Some((name, code)) => (Some(name), code),
            None => (None, None),
        };
        let source = CrashSource::new(
            CrashSourceKind::ProcessLog,
            Some(format!("pid {pid}")),
            None,
            Some(entry.raw.clone()),
            date,
            None,
        );
        let mut signal = CrashLogSignal::new(Some(pid), date, CrashKind::NativeSignal, source);
        signal.process_name = name;
        signal.exception = Some(CrashException::new(None, signal_name, code, None, None));
        Some(signal.normalized())
    }

    /// `Start proc 4321:com.x/u0a190 for next-top-activity {…}`.
    pub fn process_started(entry: &LogEntry, date: SystemTime) -> Option<CrashProcessStart> {
        let rest = entry.message.strip_prefix("Start proc ")?;
        let digits = leading_number(rest);
        let pid = digits.parse().ok()?;
        let after = rest[digits.len()..].strip_prefix(':')?;
        let name = after.split(['/', ' ']).next().filter(|name| !name.is_empty())?;
        Some(CrashProcessStart::new(pid, AndroidCrashText::package(Some(name)), name, date))
    }

    /// `ANR in com.x (com.x/.MainActivity)`: the system declared an ANR of that process. Not
    /// evidence by itself (the process lives on); the report is dropbox's `data_app_anr`.
    pub fn anr_declared_process(entry: &LogEntry) -> Option<String> {
        if entry.tag.as_deref() != Some(Self::ACTIVITY_MANAGER_TAG) {
            return None;
        }
        let name = entry.message.strip_prefix("ANR in ")?.split(' ').next()?;
        (!name.is_empty() && !name.starts_with(Self::TRAIL_HELPER_PREFIX)).then(|| name.to_owned())
    }

    /// `Process com.x (pid 4321) has died: fg  TOP`.
    pub fn process_died(entry: &LogEntry, date: SystemTime) -> Option<CrashProcessExit> {
        let text = entry.message.as_str();
        // Untrusted text: the marker is searched only after the name starts, so the slices below
        // are always well-formed.
        if !text.contains(") has died") {
            return None;
        }
        let (name, rest) = text.strip_prefix("Process ")?.split_once(" (pid ")?;
        let pid = leading_number(rest).parse().ok()?;
        if name.is_empty() {
            return None;
        }
        let source = CrashSource::new(
            CrashSourceKind::ProcessExit,
            Some(format!("pid {pid}")),
            None,
            Some(entry.raw.clone()),
            date,
            None,
        );
        Some(CrashProcessExit::new(pid, AndroidCrashText::package(Some(name)), name, date, source, None, None))
    }
}

/// What a debuggerd report says, wherever it is printed (crash buffer, dropbox, tombstone).
#[derive(Debug, Clone)]
pub struct AndroidNativeCrashText {
    pub pid: Option<i32>,
    pub process: Option<String>,
    pub exception: CrashException,
    pub abort_message: Option<String>,
    pub frames: Vec<CrashFrame>,
}

impl AndroidNativeCrashText {
    pub fn new(lines: &[&str]) -> Self {
        let mut pid = None;
        let mut process = None;
        let mut signal: Option<(String, Option<String>)> = None;
        let mut cause = None;
        let mut abort_message = None;
        let mut command_line = None;
        let mut frames = Vec::new();
        let mut in_backtrace = false;
        for line in lines {
            let trimmed = trim_blanks(line);
            if pid.is_none()
                && let Some((found_pid, found_process)) = AndroidCrashText::debuggerd_process(trimmed)
            {
                pid = Some(found_pid);
                process = found_process;
            } else if signal.is_none() && trimmed.starts_with("signal ") {
                signal = AndroidCrashText::signal(trimmed);
            } else if let Some(value) = AndroidCrashText::value("Cause", trimmed) {
                cause = Some(value.to_owned());
            } else if let Some(message) = AndroidCrashText::abort_message(trimmed) {
                abort_message = Some(message);
            } else if let Some(value) = AndroidCrashText::value("Cmdline", trimmed) {
                command_line = Some(value.to_owned());
            } else if trimmed == "backtrace:" {
                in_backtrace = true;
            } else if in_backtrace {
                if let Some(frame) = AndroidCrashText::native_frame(trimmed) {
                    frames.push(frame);
                } else if !trimmed.is_empty() {
                    in_backtrace = false;
                }
            }
        }
        let (signal, code) = match signal {
            Some((signal, code)) => (Some(signal), code),
            None => (None, None),
        };
        Self {
            pid,
            process: process.or(command_line),
            exception: CrashException::new(None, signal, code, None, cause),
            abort_message,
            frames,
        }
    }
}
