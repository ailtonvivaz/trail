use crate::logs::JavaScriptStackFrame;
use crate::text::{non_empty, prefix_bytes};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::time::SystemTime;
use trail_base::DeviceId;

macro_rules! closed_enum {
    ($(#[$meta:meta])* $name:ident { $($(#[$case_meta:meta])* $case:ident => $raw:literal,)* }) => {
        $(#[$meta])*
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
        pub enum $name {
            $($(#[$case_meta])* #[serde(rename = $raw)] $case,)*
        }

        impl $name {
            pub const ALL: &'static [Self] = &[$(Self::$case,)*];

            pub fn as_str(self) -> &'static str {
                match self {
                    $(Self::$case => $raw,)*
                }
            }

            pub fn from_raw(raw: &str) -> Option<Self> {
                Self::ALL.iter().copied().find(|value| value.as_str() == raw)
            }
        }
    };
}

closed_enum! {
    /// What kind of death a crash was, read from an explicit field of its evidence — never guessed.
    ///
    /// A crash's kind only rises as evidence arrives (`unknown` → `signal` → …); see `precedence`.
    CrashKind {
        /// Only a signal/exception type is known (iOS `.ips` without a language-level cause).
        Signal => "signal",
        /// An uncaught Objective-C exception (`*** Terminating app…` or `lastExceptionBacktrace`).
        ObjcException => "objc_exception",
        /// A Swift runtime trap with its `Fatal error:` message.
        SwiftFatal => "swift_fatal",
        /// An uncaught Java/Kotlin exception (`FATAL EXCEPTION`).
        JavaException => "java_exception",
        /// A native signal on Android (debuggerd, tombstone, `data_app_native_crash`).
        NativeSignal => "native_signal",
        /// An ANR the system itself declared (`data_app_anr`).
        Anr => "anr",
        /// A JavaScript fatal that took the native process down (`RCTFatal`, `JavascriptException`).
        JsFatal => "js_fatal",
        /// The process died unexpectedly and nothing yet says how.
        Unknown => "unknown",
    }
}

impl CrashKind {
    /// The more specific evidence wins when two apply.
    pub fn precedence(self) -> u8 {
        match self {
            Self::Unknown => 0,
            Self::Signal | Self::NativeSignal => 1,
            Self::Anr => 2,
            Self::SwiftFatal | Self::ObjcException | Self::JavaException => 3,
            Self::JsFatal => 4,
        }
    }

    /// The kind that `self` becomes once `other` is also known.
    #[must_use]
    pub fn raised(self, other: Self) -> Self {
        if other.precedence() > self.precedence() { other } else { self }
    }
}

closed_enum! {
    CrashCompleteness {
        /// Known from the death itself (and the process's own log); the system report is not in yet.
        Provisional => "provisional",
        /// The system report is attached.
        Complete => "complete",
    }
}

closed_enum! {
    /// Why a provisional crash is still provisional.
    CrashPendingReason {
        AwaitingSystemReport => "awaiting_system_report",
        /// The deadline passed and no system report matched; the crash stays provisional.
        SystemReportNotFound => "system_report_not_found",
    }
}

closed_enum! {
    /// Whose process died: an app the user installed, or part of the system. Read from what
    /// the system declared (iOS `is_first_party` / missing bundle id, Android `system_*` dropbox
    /// tag).
    CrashProcessRole {
        Application => "application",
        System => "system",
    }
}

closed_enum! {
    /// How Trail learned about the crash.
    CrashDiscovery {
        /// Trail saw the process die.
        Live => "live",
        /// Found in the system's reports, from a time Trail was not watching.
        History => "history",
    }
}

/// The platform's own words for the exception or signal, as written.
#[non_exhaustive]
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CrashException {
    /// `EXC_BAD_ACCESS`, `java.lang.IllegalStateException`, …
    #[serde(rename = "type", skip_serializing_if = "Option::is_none")]
    pub exception_type: Option<String>,
    /// `SIGSEGV`, `SIGABRT`, …
    #[serde(skip_serializing_if = "Option::is_none")]
    pub signal: Option<String>,
    /// `KERN_INVALID_ADDRESS at 0x10`, `SEGV_MAPERR`, …
    #[serde(skip_serializing_if = "Option::is_none")]
    pub subtype: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub codes: Option<String>,
    /// iOS `termination.indicator` (`Abort trap: 6`), Android `Cause:` line.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub termination: Option<String>,
}

impl CrashException {
    pub fn new(
        exception_type: Option<String>,
        signal: Option<String>,
        subtype: Option<String>,
        codes: Option<String>,
        termination: Option<String>,
    ) -> Self {
        Self {
            exception_type: non_empty(exception_type),
            signal: non_empty(signal),
            subtype: non_empty(subtype),
            codes: non_empty(codes),
            termination: non_empty(termination),
        }
    }

    /// Fills only what `self` does not already say: evidence adds, never overwrites.
    #[must_use]
    pub fn merged(&self, other: Option<&Self>) -> Self {
        let Some(other) = other else { return self.clone() };
        let fill = |mine: &Option<String>, theirs: &Option<String>| mine.clone().or_else(|| theirs.clone());
        Self {
            exception_type: fill(&self.exception_type, &other.exception_type),
            signal: fill(&self.signal, &other.signal),
            subtype: fill(&self.subtype, &other.subtype),
            codes: fill(&self.codes, &other.codes),
            termination: fill(&self.termination, &other.termination),
        }
    }
}

/// One stack frame as the report wrote it.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CrashFrame {
    pub index: i64,
    /// The image (library/binary) name, when the report names one.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub image: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub symbol: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub symbol_offset: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub image_offset: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub file: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub line: Option<i64>,
    /// The source line when the frame came from text (Android), exactly as read.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub raw: Option<String>,
}

impl CrashFrame {
    /// The same frame with blank texts dropped.
    #[must_use]
    pub fn normalized(self) -> Self {
        Self {
            image: non_empty(self.image),
            symbol: non_empty(self.symbol),
            file: non_empty(self.file),
            raw: non_empty(self.raw),
            ..self
        }
    }

    /// Whether the report itself located the frame in source.
    pub fn has_source_location(&self) -> bool {
        self.file.is_some() && self.line.is_some()
    }
}

#[non_exhaustive]
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CrashThread {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub index: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub queue: Option<String>,
    pub frames: Vec<CrashFrame>,
}

impl CrashThread {
    pub fn new(index: Option<i64>, name: Option<String>, queue: Option<String>, frames: Vec<CrashFrame>) -> Self {
        let frames = frames.into_iter().map(CrashFrame::normalized).collect();
        Self { index, name: non_empty(name), queue: non_empty(queue), frames }
    }
}

#[non_exhaustive]
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CrashApplicationInfo {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub build: Option<String>,
}

impl CrashApplicationInfo {
    pub fn new(version: Option<String>, build: Option<String>) -> Self {
        Self { version: non_empty(version), build: non_empty(build) }
    }
}

closed_enum! {
    CrashSourceKind {
        /// The host saw the process exit (iOS kqueue, Android ActivityManager).
        ProcessExit => "process_exit",
        /// The process's own log (os_log / logcat main).
        ProcessLog => "process_log",
        /// The system crash report (iOS `.ips`).
        SystemReport => "system_report",
        /// Android's `crash` log buffer.
        CrashBuffer => "crash_buffer",
        /// An Android dropbox entry.
        Dropbox => "dropbox",
        /// An Android tombstone.
        Tombstone => "tombstone",
    }
}

/// Where a piece of the crash came from, kept raw.
#[non_exhaustive]
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CrashSource {
    pub kind: CrashSourceKind,
    /// The original location: a file path, `<tag>@<epoch-ms>` for dropbox, a pid for an exit.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reference: Option<String>,
    /// A copy kept with the crash, relative to its folder in the collection.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub file: Option<String>,
    /// Raw lines, as read, cut to `MAXIMUM_EXCERPT_BYTES` at a line boundary.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub excerpt: Option<String>,
    #[serde(with = "crate::dates")]
    pub captured_at: SystemTime,
    /// The system report's own id when this source is one: every report a crash absorbed stays
    /// known, so none comes back as a crash of its own (dedup).
    #[serde(rename = "systemReportId", skip_serializing_if = "Option::is_none")]
    pub system_report_id: Option<String>,
}

impl CrashSource {
    pub const MAXIMUM_EXCERPT_BYTES: usize = 16 * 1_024;

    pub fn new(
        kind: CrashSourceKind,
        reference: Option<String>,
        file: Option<String>,
        excerpt: Option<String>,
        captured_at: SystemTime,
        system_report_id: Option<String>,
    ) -> Self {
        Self {
            kind,
            reference: non_empty(reference),
            file: non_empty(file),
            excerpt: non_empty(excerpt).map(|excerpt| Self::bounded(&excerpt)),
            captured_at,
            system_report_id: non_empty(system_report_id),
        }
    }

    /// The same source, now with its copy inside the collection.
    #[must_use]
    pub fn kept_as(&self, file: impl Into<String>) -> Self {
        Self::new(
            self.kind,
            self.reference.clone(),
            Some(file.into()),
            self.excerpt.clone(),
            self.captured_at,
            self.system_report_id.clone(),
        )
    }

    /// The same source, naming the system report it is.
    #[must_use]
    pub fn identified(&self, system_report_id: impl Into<String>) -> Self {
        Self::new(
            self.kind,
            self.reference.clone(),
            self.file.clone(),
            self.excerpt.clone(),
            self.captured_at,
            Some(system_report_id.into()),
        )
    }

    fn bounded(text: &str) -> String {
        if text.len() <= Self::MAXIMUM_EXCERPT_BYTES {
            return text.to_owned();
        }
        let mut kept = String::new();
        for line in text.split('\n') {
            if kept.len() + line.len() + 1 > Self::MAXIMUM_EXCERPT_BYTES {
                break;
            }
            kept.push_str(line);
            kept.push('\n');
        }
        kept
    }
}

/// A crash of one process on one device, raw and multi-source.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CrashReport {
    pub id: String,
    #[serde(rename = "deviceId")]
    pub device_id: DeviceId,
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    pub process_name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pid: Option<i32>,
    pub process_role: CrashProcessRole,
    pub discovery: CrashDiscovery,
    pub kind: CrashKind,
    pub completeness: CrashCompleteness,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pending_reason: Option<CrashPendingReason>,
    #[serde(with = "crate::dates")]
    pub occurred_at: SystemTime,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub exception: Option<CrashException>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub crashed_thread: Option<CrashThread>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub exception_frames: Option<Vec<CrashFrame>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub javascript_frames: Option<Vec<JavaScriptStackFrame>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub application: Option<CrashApplicationInfo>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub os_version: Option<String>,
    /// The system report's own identity (`incident_id`, `<tag>@<epoch-ms>`): the dedup key.
    #[serde(rename = "systemReportId", skip_serializing_if = "Option::is_none")]
    pub system_report_id: Option<String>,
    pub sources: Vec<CrashSource>,
}

impl CrashReport {
    /// A crash with only its identity; evidence fills the rest.
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        id: impl Into<String>,
        device_id: DeviceId,
        application_id: Option<String>,
        process_name: impl Into<String>,
        pid: Option<i32>,
        process_role: CrashProcessRole,
        discovery: CrashDiscovery,
        kind: CrashKind,
        completeness: CrashCompleteness,
        occurred_at: SystemTime,
    ) -> Self {
        Self {
            id: id.into(),
            device_id,
            application_id: non_empty(application_id),
            process_name: process_name.into(),
            pid,
            process_role,
            discovery,
            kind,
            completeness,
            pending_reason: None,
            occurred_at,
            exception: None,
            message: None,
            crashed_thread: None,
            exception_frames: None,
            javascript_frames: None,
            application: None,
            os_version: None,
            system_report_id: None,
            sources: Vec::new(),
        }
    }

    /// Every system report this crash absorbed (its own and any second one).
    pub fn known_system_report_ids(&self) -> HashSet<String> {
        self.sources
            .iter()
            .filter_map(|source| source.system_report_id.clone())
            .chain(self.system_report_id.clone())
            .collect()
    }
}

/// The compact view an agent or a terminal gets by default.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CrashReportSummary {
    pub id: String,
    #[serde(rename = "deviceId")]
    pub device_id: DeviceId,
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    pub process_name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pid: Option<i32>,
    pub process_role: CrashProcessRole,
    pub discovery: CrashDiscovery,
    pub kind: CrashKind,
    pub completeness: CrashCompleteness,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pending_reason: Option<CrashPendingReason>,
    #[serde(with = "crate::dates")]
    pub occurred_at: SystemTime,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub exception: Option<CrashException>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    /// The app's version and build as the system report wrote them (the build that crashed).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub application: Option<CrashApplicationInfo>,
    /// The first frames of the crashed thread, then those the report located in source.
    pub frames: Vec<CrashFrame>,
}

impl CrashReportSummary {
    pub const MAXIMUM_MESSAGE_BYTES: usize = 1_024;
    pub const LEADING_FRAME_COUNT: usize = 8;
    pub const MAXIMUM_FRAMES: usize = 16;

    pub fn new(report: &CrashReport) -> Self {
        Self {
            id: report.id.clone(),
            device_id: report.device_id.clone(),
            application_id: report.application_id.clone(),
            process_name: report.process_name.clone(),
            pid: report.pid,
            process_role: report.process_role,
            discovery: report.discovery,
            kind: report.kind,
            completeness: report.completeness,
            pending_reason: report.pending_reason,
            occurred_at: report.occurred_at,
            exception: report.exception.clone(),
            message: report.message.as_deref().map(|message| Self::prefix(message, Self::MAXIMUM_MESSAGE_BYTES)),
            application: report.application.clone(),
            frames: Self::frames_of(report),
        }
    }

    fn frames_of(report: &CrashReport) -> Vec<CrashFrame> {
        let all = report.crashed_thread.as_ref().map_or(&[][..], |thread| &thread.frames);
        let mut picked: Vec<CrashFrame> = all.iter().take(Self::LEADING_FRAME_COUNT).cloned().collect();
        let mut seen: HashSet<i64> = picked.iter().map(|frame| frame.index).collect();
        for frame in all.iter().skip(Self::LEADING_FRAME_COUNT).filter(|frame| frame.has_source_location()) {
            if picked.len() >= Self::MAXIMUM_FRAMES {
                break;
            }
            if seen.insert(frame.index) {
                picked.push(frame.clone());
            }
        }
        picked
    }

    /// The first line to show for the crash: its message, else exception and signal.
    pub fn headline(&self) -> String {
        if let Some(first) =
            self.message.as_deref().and_then(|message| message.split('\n').find(|line| !line.is_empty()))
        {
            return first.to_owned();
        }
        let parts: Vec<&str> = self
            .exception
            .iter()
            .flat_map(|exception| [exception.exception_type.as_deref(), exception.signal.as_deref()])
            .flatten()
            .collect();
        if parts.is_empty() { "process exited".to_owned() } else { parts.join(" ") }
    }

    /// `text` cut to at most `bytes` UTF-8 bytes, on a character boundary.
    pub fn prefix(text: &str, bytes: usize) -> String {
        prefix_bytes(text, bytes)
    }
}
