use crate::crashes::{
    CrashApplicationInfo, CrashDiscovery, CrashException, CrashFrame, CrashKind, CrashProcessRole, CrashSource,
    CrashThread,
};
use crate::logs::JavaScriptStackFrame;
use crate::subscription::Subscription;
use crate::text::non_empty;
use async_trait::async_trait;
use std::hash::{Hash, Hasher};
use std::path::PathBuf;
use std::time::SystemTime;
use trail_application::InstalledApplication;
use trail_base::{DeviceId, DeviceNamespace, TrailResult};

/// The host saw a process of the device end (iOS kqueue `NOTE_EXIT`, Android `has died`).
#[non_exhaustive]
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct CrashProcessExit {
    pub pid: i32,
    pub application_id: Option<String>,
    pub process_name: String,
    pub at: SystemTime,
    pub source: CrashSource,
    /// The signal that ended the process when the platform said so (iOS
    /// `monitorprocesstermination`); `None` when it did not (a process list diff, Android).
    pub terminating_signal: Option<i32>,
    /// Whether the platform said a core dump was created for it; `None` when it did not say.
    pub core_dump_created: Option<bool>,
}

impl CrashProcessExit {
    /// Signals that mean the process crashed: SIGILL, SIGTRAP, SIGABRT, SIGFPE, SIGBUS, SIGSEGV,
    /// SIGSYS (Darwin numbers).
    pub const FATAL_SIGNALS: [i32; 7] = [4, 5, 6, 8, 10, 11, 12];

    #[allow(clippy::too_many_arguments)]
    pub fn new(
        pid: i32,
        application_id: Option<String>,
        process_name: impl Into<String>,
        at: SystemTime,
        source: CrashSource,
        terminating_signal: Option<i32>,
        core_dump_created: Option<bool>,
    ) -> Self {
        Self {
            pid,
            application_id: non_empty(application_id),
            process_name: process_name.into(),
            at,
            source,
            terminating_signal,
            core_dump_created,
        }
    }

    /// The platform's own word that the process crashed: a fatal signal or a core dump.
    /// `SIGKILL`/`SIGTERM` and a plain exit are not (they are a crash only with a system report).
    /// False when the platform said nothing.
    pub fn fatal(terminating_signal: Option<i32>, core_dump_created: Option<bool>) -> bool {
        core_dump_created == Some(true)
            || terminating_signal.is_some_and(|signal| Self::FATAL_SIGNALS.contains(&signal))
    }

    pub fn is_fatal(&self) -> bool {
        Self::fatal(self.terminating_signal, self.core_dump_created)
    }
}

/// A process of the device started (iOS: a new user-app process under `launchd_sim`; Android:
/// ActivityManager's `Start proc`). Not crash evidence: it tells the daemon an app that died is
/// running again, so it stops answering for it with that crash.
#[non_exhaustive]
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct CrashProcessStart {
    pub pid: i32,
    pub application_id: Option<String>,
    pub process_name: String,
    pub at: SystemTime,
}

impl CrashProcessStart {
    pub fn new(pid: i32, application_id: Option<String>, process_name: impl Into<String>, at: SystemTime) -> Self {
        Self { pid, application_id: non_empty(application_id), process_name: process_name.into(), at }
    }
}

/// A process's own log said it is going down, and how. Arrives before or right after the
/// death; never decides a crash by itself.
#[non_exhaustive]
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct CrashLogSignal {
    pub pid: Option<i32>,
    pub application_id: Option<String>,
    pub process_name: Option<String>,
    pub at: SystemTime,
    pub kind: CrashKind,
    pub message: Option<String>,
    pub exception: Option<CrashException>,
    /// A stack the log carried (Android `FATAL EXCEPTION`, debuggerd backtrace).
    pub frames: Option<Vec<CrashFrame>>,
    pub thread_name: Option<String>,
    pub javascript_frames: Option<Vec<JavaScriptStackFrame>>,
    /// The line itself proves the process is ending (Android's uncaught-exception handler): a
    /// crash even while the death is held back, as the "keeps stopping" dialog does.
    pub is_fatal: bool,
    pub source: CrashSource,
}

impl CrashLogSignal {
    /// A signal with only what every line has; set the rest as the log carried it.
    pub fn new(pid: Option<i32>, at: SystemTime, kind: CrashKind, source: CrashSource) -> Self {
        Self {
            pid,
            application_id: None,
            process_name: None,
            at,
            kind,
            message: None,
            exception: None,
            frames: None,
            thread_name: None,
            javascript_frames: None,
            is_fatal: false,
            source,
        }
    }

    /// The same signal with blank texts and empty stacks dropped.
    #[must_use]
    pub fn normalized(self) -> Self {
        Self {
            application_id: non_empty(self.application_id),
            process_name: non_empty(self.process_name),
            message: non_empty(self.message),
            frames: self
                .frames
                .filter(|frames| !frames.is_empty())
                .map(|frames| frames.into_iter().map(CrashFrame::normalized).collect()),
            thread_name: non_empty(self.thread_name),
            javascript_frames: self.javascript_frames.filter(|frames| !frames.is_empty()),
            ..self
        }
    }

    #[must_use]
    pub fn with_application_id(mut self, application_id: Option<String>) -> Self {
        self.application_id = non_empty(application_id);
        self
    }

    #[must_use]
    pub fn with_process_name(mut self, process_name: Option<String>) -> Self {
        self.process_name = non_empty(process_name);
        self
    }

    #[must_use]
    pub fn with_message(mut self, message: Option<String>) -> Self {
        self.message = non_empty(message);
        self
    }
}

/// Raw bytes of a system report to keep with the crash.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum CrashAttachment {
    /// A file the system wrote (iOS `.ips`); the collection copies it.
    File(PathBuf),
    /// Text read from a command (Android dropbox); the collection writes it under `name`.
    Contents { name: String, data: Vec<u8> },
}

/// What a platform report parser read from one system crash report.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct CrashSystemReport {
    pub system_report_id: String,
    pub pid: Option<i32>,
    pub process_name: String,
    pub application_id: Option<String>,
    pub process_role: CrashProcessRole,
    pub occurred_at: SystemTime,
    pub kind: CrashKind,
    pub exception: Option<CrashException>,
    /// Only when the report carries the process's own words (Android dropbox body, ANR subject).
    pub message: Option<String>,
    pub crashed_thread: Option<CrashThread>,
    pub exception_frames: Option<Vec<CrashFrame>>,
    pub application: Option<CrashApplicationInfo>,
    pub os_version: Option<String>,
    pub source: CrashSource,
    pub attachment: Option<CrashAttachment>,
}

impl CrashSystemReport {
    /// A report with only what identifies it; set the rest as the parser reads it.
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        system_report_id: impl Into<String>,
        pid: Option<i32>,
        process_name: impl Into<String>,
        application_id: Option<String>,
        process_role: CrashProcessRole,
        occurred_at: SystemTime,
        kind: CrashKind,
        source: CrashSource,
    ) -> Self {
        Self {
            system_report_id: system_report_id.into(),
            pid,
            process_name: process_name.into(),
            application_id: non_empty(application_id),
            process_role,
            occurred_at,
            kind,
            exception: None,
            message: None,
            crashed_thread: None,
            exception_frames: None,
            application: None,
            os_version: None,
            source,
            attachment: None,
        }
    }

    /// The same report with blank texts and empty stacks dropped.
    #[must_use]
    pub fn normalized(self) -> Self {
        Self {
            application_id: non_empty(self.application_id),
            message: non_empty(self.message),
            exception_frames: self
                .exception_frames
                .filter(|frames| !frames.is_empty())
                .map(|frames| frames.into_iter().map(CrashFrame::normalized).collect()),
            os_version: non_empty(self.os_version),
            ..self
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
// Events move one at a time through a bounded stream; boxing would only add an allocation.
#[allow(clippy::large_enum_variant)]
pub enum CrashEvidence {
    ProcessStarted(CrashProcessStart),
    /// A watched process just ended, before the platform confirmed it as an app's exit (the iOS
    /// watcher waits to tell it from the whole Simulator stopping). Never a crash by itself: it
    /// only tells an action in flight that its app may have died, so it waits for the evidence.
    ProcessEnded(CrashProcessExit),
    ProcessExited(CrashProcessExit),
    LogSignal(CrashLogSignal),
    SystemReport(Box<CrashSystemReport>, CrashDiscovery),
}

/// One device's crash evidence as it happens. Closing is idempotent.
pub type CrashEvidenceSubscription = Subscription<CrashEvidence>;

/// Which device to watch. Watching only reads (process table, system reports, logs): it controls
/// nothing on the device.
#[derive(Debug, Clone)]
pub struct CrashWatchTarget<S> {
    pub device_id: DeviceId,
    /// Installed apps with their bundle path, so a process can be named by its app.
    pub applications: Vec<InstalledApplication>,
    /// The passive access to the device's Session generation, for a provider whose evidence
    /// only exists behind the device's own channel (a physical iPhone's process list and crash
    /// reports travel its tunnel). It holds no lease and is valid for one generation. Simulator and
    /// emulator providers ignore it. Not part of the target's identity.
    pub session: Option<S>,
}

impl<S> CrashWatchTarget<S> {
    pub fn new(device_id: DeviceId, applications: Vec<InstalledApplication>, session: Option<S>) -> Self {
        Self { device_id, applications, session }
    }
}

impl<S> PartialEq for CrashWatchTarget<S> {
    fn eq(&self, other: &Self) -> bool {
        self.device_id == other.device_id && self.applications == other.applications
    }
}

impl<S> Eq for CrashWatchTarget<S> {}

impl<S> Hash for CrashWatchTarget<S> {
    fn hash<H: Hasher>(&self, state: &mut H) {
        self.device_id.hash(state);
        self.applications.hash(state);
    }
}

/// A platform's crash evidence: live (`watch`) and from its stored reports (`history`). `S` is
/// the passive access to a Session generation.
#[async_trait]
pub trait CrashEvidenceProvider<S: Send + Sync + 'static>: Send + Sync {
    fn namespace(&self) -> DeviceNamespace;

    async fn watch(&self, target: &CrashWatchTarget<S>) -> TrailResult<CrashEvidenceSubscription>;

    /// Every system report of this device the platform still keeps, oldest first.
    async fn history(&self, target: &CrashWatchTarget<S>) -> TrailResult<Vec<CrashSystemReport>>;

    /// Whether the evidence only exists behind a Session generation (a physical iPhone). The
    /// monitor then follows the device's Session generations instead of watching on its own: it
    /// opens `watch`/`history` with `CrashWatchTarget::session` on each ready generation, closes
    /// when it ends, and never opens, keeps or extends a Session.
    fn requires_session(&self) -> bool {
        false
    }

    /// The device's installed apps, read through `target.session`, for a provider that requires a
    /// Session (the monitor must not open one to ask). Providers that do not return none: the
    /// monitor's own lookup serves them.
    async fn installed_applications(&self, _target: &CrashWatchTarget<S>) -> TrailResult<Vec<InstalledApplication>> {
        Ok(Vec::new())
    }
}

