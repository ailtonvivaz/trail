use crate::crashes::{
    CrashCompleteness, CrashDiscovery, CrashEvidence, CrashKind, CrashLogSignal, CrashPendingReason, CrashProcessExit,
    CrashProcessRole, CrashReport, CrashSourceKind, CrashSystemReport, CrashThread, ExpectedExitBook,
    ExpectedExitToken,
};
use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::time::{Duration, SystemTime};
use trail_base::DeviceId;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum CrashAssemblerChange {
    Created(CrashReport),
    Updated(CrashReport),
}

impl CrashAssemblerChange {
    pub fn report(&self) -> &CrashReport {
        match self {
            Self::Created(report) | Self::Updated(report) => report,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct CrashAssemblerConfiguration {
    /// How long a provisional crash waits for its system report before saying it was not found.
    pub report_deadline: Duration,
    /// How far before a death a process's own crash log still belongs to it.
    pub signal_lookback: Duration,
    /// How far after a death a crash log still belongs to it.
    pub signal_lateness: Duration,
    /// A system report's own time may precede the observed death by this much (it is the capture
    /// time, taken before the process is reaped)…
    pub report_lead: Duration,
    /// …or follow it by this much (Android stamps a dropbox entry when it is added, seconds after
    /// the death under load).
    pub report_lag: Duration,
    /// A crash stays matchable (a late report completes it) this long after its death.
    pub retention: Duration,
}

impl Default for CrashAssemblerConfiguration {
    fn default() -> Self {
        Self {
            report_deadline: Duration::from_secs(30),
            signal_lookback: Duration::from_secs(30),
            signal_lateness: Duration::from_secs(5),
            report_lead: Duration::from_secs(60),
            report_lag: Duration::from_secs(30),
            retention: Duration::from_secs(600),
        }
    }
}

#[derive(Debug, Clone)]
struct Tracked {
    report: CrashReport,
    exited_at: SystemTime,
}

/// Makes the id of a new crash from the moment it happened.
pub type CrashIdMaker = Arc<dyn Fn(SystemTime) -> String + Send + Sync>;

/// Joins one device's crash evidence into [`CrashReport`]s. Pure: no I/O, the clock
/// comes in with each call, so the same evidence always gives the same reports.
///
/// An exit alone is not a crash: swiping the app away, `exit(0)` or Android reclaiming a cached
/// process exit the same way, and the host cannot read the exit status of a process it did not
/// start. An exit becomes a crash only with crash evidence — the process's own crash log, Android's
/// crash buffer, or the system report. With a log, the crash is born
/// `provisional` and becomes `complete` when its system report arrives; an exit with no evidence by
/// `report_deadline` is dropped (`drain_dropped_exits`, for the caller to log). Evidence only adds
/// to a crash; nothing already written is rewritten.
#[derive(Clone)]
pub struct CrashAssembler {
    device_id: DeviceId,
    configuration: CrashAssemblerConfiguration,
    expected_exits: ExpectedExitBook,
    make_id: CrashIdMaker,
    known_system_report_ids: HashSet<String>,
    tracked: Vec<Tracked>,
    /// Crashes the user deleted while still matchable: later evidence of the same death is
    /// swallowed instead of bringing them back.
    forgotten: Vec<Tracked>,
    /// Exits with no crash evidence yet, oldest first.
    pending_exits: Vec<CrashProcessExit>,
    /// Exits whose deadline passed with no evidence, until the caller drains them.
    dropped_exits: Vec<CrashProcessExit>,
    /// When each live process was seen starting, so an exit Trail asked for covers only the
    /// processes that already ran when it asked (a relaunched app that crashes is still a crash).
    started_at: HashMap<i32, SystemTime>,
    recent_signals: Vec<CrashLogSignal>,
    /// Pids whose exit Trail asked for, with when that stops mattering.
    expected_pids: HashMap<i32, SystemTime>,
}

impl CrashAssembler {
    pub const MAXIMUM_RECENT_SIGNALS: usize = 64;

    pub fn new(
        device_id: DeviceId,
        configuration: CrashAssemblerConfiguration,
        known_system_report_ids: HashSet<String>,
        make_id: CrashIdMaker,
    ) -> Self {
        Self {
            device_id,
            configuration,
            expected_exits: ExpectedExitBook::new(),
            make_id,
            known_system_report_ids,
            tracked: Vec::new(),
            forgotten: Vec::new(),
            pending_exits: Vec::new(),
            dropped_exits: Vec::new(),
            started_at: HashMap::new(),
            recent_signals: Vec::new(),
            expected_pids: HashMap::new(),
        }
    }

    pub fn device_id(&self) -> &DeviceId {
        &self.device_id
    }

    pub fn configuration(&self) -> CrashAssemblerConfiguration {
        self.configuration
    }

    pub fn expected_exits(&self) -> &ExpectedExitBook {
        &self.expected_exits
    }

    // Expected exits

    pub fn begin_expected_exit(&mut self, application_id: Option<String>, date: SystemTime) -> ExpectedExitToken {
        self.expected_exits.begin(application_id, date)
    }

    pub fn settle_expected_exit(&mut self, token: ExpectedExitToken, date: SystemTime, grace: Duration) {
        self.expected_exits.settle(token, date, grace);
    }

    // Evidence

    pub fn ingest(&mut self, evidence: CrashEvidence, _now: SystemTime) -> Vec<CrashAssemblerChange> {
        match evidence {
            CrashEvidence::ProcessStarted(start) => {
                self.started_at.insert(start.pid, start.at);
                Vec::new()
            }
            // The confirmed `ProcessExited` follows; this one only informs actions in flight.
            CrashEvidence::ProcessEnded(_) => Vec::new(),
            CrashEvidence::ProcessExited(exit) => self.ingest_exit(exit),
            CrashEvidence::LogSignal(signal) => self.ingest_signal(signal.normalized()),
            CrashEvidence::SystemReport(report, discovery) => self.ingest_report(&report.normalized(), discovery),
        }
    }

    /// Provisional crashes past their deadline say so; exits with no evidence by then are dropped;
    /// old state is forgotten.
    pub fn tick(&mut self, now: SystemTime) -> Vec<CrashAssemblerChange> {
        let deadline = self.configuration.report_deadline;
        let (due, waiting): (Vec<_>, Vec<_>) =
            std::mem::take(&mut self.pending_exits).into_iter().partition(|exit| now >= exit.at + deadline);
        self.dropped_exits.extend(due);
        self.pending_exits = waiting;
        let mut changes = Vec::new();
        for item in &mut self.tracked {
            if item.report.completeness == CrashCompleteness::Provisional
                && item.report.pending_reason == Some(CrashPendingReason::AwaitingSystemReport)
                && now >= item.exited_at + deadline
            {
                item.report.pending_reason = Some(CrashPendingReason::SystemReportNotFound);
                changes.push(CrashAssemblerChange::Updated(item.report.clone()));
            }
        }
        let retention = self.configuration.retention;
        self.tracked.retain(|item| now <= item.exited_at + retention);
        self.forgotten.retain(|item| now <= item.exited_at + retention);
        let signal_window = self.configuration.signal_lookback + self.configuration.signal_lateness;
        self.recent_signals.retain(|signal| now <= signal.at + signal_window);
        self.expected_pids.retain(|_, until| *until >= now);
        self.expected_exits.prune(now);
        changes
    }

    /// The earliest moment a `tick` changes what an observer sees: a pending exit is dropped, or a
    /// provisional crash says its system report was not found. `None` when nothing waits on a
    /// deadline. The housekeeping `tick` also does (forgetting old state) is not a deadline: it
    /// changes nothing visible, so the caller may run it on a long interval.
    pub fn next_deadline(&self) -> Option<SystemTime> {
        let deadline = self.configuration.report_deadline;
        let pending = self.pending_exits.iter().map(|exit| exit.at + deadline);
        let provisional = self
            .tracked
            .iter()
            .filter(|item| {
                item.report.completeness == CrashCompleteness::Provisional
                    && item.report.pending_reason == Some(CrashPendingReason::AwaitingSystemReport)
            })
            .map(|item| item.exited_at + deadline);
        pending.chain(provisional).min()
    }

    /// Exits dropped since the last call: they ended with no crash evidence by the deadline.
    pub fn drain_dropped_exits(&mut self) -> Vec<CrashProcessExit> {
        std::mem::take(&mut self.dropped_exits)
    }

    /// Puts back a tracked crash the caller amended (e.g. a source now kept in the collection),
    /// so the next change carries it. Unknown ids are ignored.
    pub fn amend(&mut self, report: CrashReport) {
        if let Some(item) = self.tracked.iter_mut().find(|item| item.report.id == report.id) {
            item.report = report;
        }
    }

    /// The user deleted these crashes: they stop changing, and later evidence of the same death
    /// (a late system report, a log line) is swallowed instead of making them again.
    pub fn forget(&mut self, crash_ids: &HashSet<String>) {
        let (leaving, staying): (Vec<_>, Vec<_>) =
            std::mem::take(&mut self.tracked).into_iter().partition(|item| crash_ids.contains(&item.report.id));
        self.tracked = staying;
        for item in &leaving {
            self.known_system_report_ids.extend(item.report.known_system_report_ids());
        }
        self.forgotten.extend(leaving);
    }

    /// Whether `system_report` is a report of a crash the user deleted (the caller remembers it so
    /// it never comes back from the system's history either).
    pub fn belongs_to_forgotten(&self, system_report: &CrashSystemReport) -> bool {
        self.forgotten.iter().any(|item| self.matches(system_report, item, false))
    }

    /// Whether `system_report` is the system's report of an exit Trail asked for (terminate, reset,
    /// relaunch): never a crash, live or later from history (the caller remembers it).
    pub fn is_expected_exit(&self, system_report: &CrashSystemReport) -> bool {
        system_report
            .pid
            .and_then(|pid| self.expected_pids.get(&pid))
            .is_some_and(|until| system_report.occurred_at <= *until)
    }

    /// A crash still matchable by later evidence, by id.
    pub fn tracked_report(&self, id: &str) -> Option<&CrashReport> {
        self.tracked.iter().find(|item| item.report.id == id).map(|item| &item.report)
    }

    fn ingest_exit(&mut self, exit: CrashProcessExit) -> Vec<CrashAssemblerChange> {
        let process_start = self.started_at.remove(&exit.pid);
        if self.expected_exits.covers(exit.application_id.as_deref(), process_start, exit.at) {
            self.expected_pids.insert(exit.pid, exit.at + self.configuration.report_lead);
            self.recent_signals.retain(|signal| signal.pid != Some(exit.pid));
            return Vec::new();
        }
        // A second notice of the same death (Android's `has died` after the crash log, as late as
        // the report deadline when a "keeps stopping" dialog held the process), or one of a crash
        // the user already deleted.
        let lateness = self.configuration.signal_lateness;
        let held = lateness.max(self.configuration.report_deadline);
        let same_death = |item: &Tracked| {
            item.report.pid == Some(exit.pid)
                && exit.at >= item.exited_at - lateness
                && exit.at <= item.exited_at + held
        };
        // The death of a crash a fatal line already made joins it as a source.
        if let Some(item) = self.tracked.iter_mut().rev().find(|item| same_death(item))
            && !item.report.sources.iter().any(|source| source.kind == CrashSourceKind::ProcessExit)
        {
            item.report.sources.push(exit.source);
            return vec![CrashAssemblerChange::Updated(item.report.clone())];
        }
        if self.tracked.iter().chain(&self.forgotten).any(same_death)
            || self
                .pending_exits
                .iter()
                .any(|pending| pending.pid == exit.pid && distance(pending.at, exit.at) <= lateness)
        {
            return Vec::new();
        }

        // A signal is stamped when its line is read, which can be just after the death the exit
        // reports (the exit itself is noticed later, after the settle). Only a signal naming this
        // pid may be that late; one matched by app alone could be the next process's death.
        let earliest = exit.at - self.configuration.signal_lookback;
        let latest = exit.at + lateness;
        let probe = Self::report_for(&exit, String::new(), &self.device_id);
        let belongs = |signal: &CrashLogSignal| {
            signal.at >= earliest
                && signal.at <= if signal.pid == Some(exit.pid) { latest } else { exit.at }
                && Self::signal_belongs(signal, &probe)
        };
        // A fatal signal or core dump the platform itself reported (iOS device) is crash
        // evidence: the crash is created now, provisional, and the system report completes it
        // when it lands.
        if !self.recent_signals.iter().any(&belongs) && !exit.is_fatal() {
            // No crash evidence yet: a log, the crash buffer or the system report may still come.
            self.pending_exits.push(exit);
            return Vec::new();
        }
        let (belonging, others): (Vec<_>, Vec<_>) =
            std::mem::take(&mut self.recent_signals).into_iter().partition(belongs);
        self.recent_signals = others;
        let mut report = Self::report_for(&exit, (self.make_id)(exit.at), &self.device_id);
        for signal in &belonging {
            Self::apply_signal(signal, &mut report);
        }
        self.tracked.push(Tracked { report: report.clone(), exited_at: exit.at });
        vec![CrashAssemblerChange::Created(report)]
    }

    /// A provisional live crash from an exit, before any evidence is applied.
    fn report_for(exit: &CrashProcessExit, id: String, device_id: &DeviceId) -> CrashReport {
        let mut report = CrashReport::new(
            id,
            device_id.clone(),
            exit.application_id.clone(),
            exit.process_name.clone(),
            Some(exit.pid),
            CrashProcessRole::Application,
            CrashDiscovery::Live,
            CrashKind::Unknown,
            CrashCompleteness::Provisional,
            exit.at,
        );
        report.pending_reason = Some(CrashPendingReason::AwaitingSystemReport);
        report.sources.push(exit.source.clone());
        report
    }

    /// Promotes a pending exit to a crash now that evidence arrived.
    fn promote(&mut self, index: usize) -> CrashReport {
        let exit = self.pending_exits.remove(index);
        Self::report_for(&exit, (self.make_id)(exit.at), &self.device_id)
    }

    /// Takes the recent signals of `report`'s process between `earliest` and `latest` into it.
    fn absorb_recent_signals(&mut self, report: &mut CrashReport, earliest: SystemTime, latest: SystemTime) {
        let (belonging, others): (Vec<_>, Vec<_>) = std::mem::take(&mut self.recent_signals)
            .into_iter()
            .partition(|signal| signal.at >= earliest && signal.at <= latest && Self::signal_belongs(signal, report));
        self.recent_signals = others;
        for signal in &belonging {
            Self::apply_signal(signal, report);
        }
    }

    fn ingest_signal(&mut self, signal: CrashLogSignal) -> Vec<CrashAssemblerChange> {
        if let Some(until) = signal.pid.and_then(|pid| self.expected_pids.get(&pid))
            && signal.at <= *until
        {
            return Vec::new();
        }
        let lookback = self.configuration.signal_lookback;
        let lateness = self.configuration.signal_lateness;
        let belongs_to_death = |item: &Tracked| {
            Self::signal_belongs(&signal, &item.report)
                && signal.at >= item.exited_at - lookback
                && signal.at <= item.exited_at + lateness
        };
        if self.forgotten.iter().any(belongs_to_death) {
            return Vec::new();
        }
        if let Some(item) = self.tracked.iter_mut().rev().find(|item| belongs_to_death(item)) {
            Self::apply_signal(&signal, &mut item.report);
            return vec![CrashAssemblerChange::Updated(item.report.clone())];
        }
        // A crash log right after an exit with no evidence yet (Android's debuggerd block lands
        // seconds after the death) makes it a crash.
        let pending = self.pending_exits.iter().rposition(|exit| {
            Self::signal_belongs(&signal, &Self::report_for(exit, String::new(), &self.device_id))
                && signal.at >= exit.at - lookback
                && signal.at <= exit.at + lateness
        });
        if let Some(index) = pending {
            let exited_at = self.pending_exits[index].at;
            let mut report = self.promote(index);
            Self::apply_signal(&signal, &mut report);
            self.tracked.push(Tracked { report: report.clone(), exited_at });
            return vec![CrashAssemblerChange::Created(report)];
        }
        // A fatal line is the crash itself: the death may be held back (Android's "keeps
        // stopping" dialog keeps the process alive), and the action that caused it must hear now.
        if signal.is_fatal
            && let Some(pid) = signal.pid
        {
            let process_name = signal
                .process_name
                .clone()
                .or_else(|| signal.application_id.clone())
                .unwrap_or_else(|| format!("pid {pid}"));
            // A fatal that names neither a package nor a process is not an app's: a shell tool
            // that ran on the device (`uiautomator`, `am`) prints `PID:` with no `Process:` line.
            // Counting it as an app crash would fail the next action of whichever app the agent is
            // driving. The system report can still upgrade it.
            let role = if signal.application_id.is_none() && signal.process_name.is_none() {
                CrashProcessRole::System
            } else {
                CrashProcessRole::Application
            };
            let mut report = CrashReport::new(
                (self.make_id)(signal.at),
                self.device_id.clone(),
                signal.application_id.clone(),
                process_name,
                Some(pid),
                role,
                CrashDiscovery::Live,
                CrashKind::Unknown,
                CrashCompleteness::Provisional,
                signal.at,
            );
            report.pending_reason = Some(CrashPendingReason::AwaitingSystemReport);
            Self::apply_signal(&signal, &mut report);
            self.tracked.push(Tracked { report: report.clone(), exited_at: signal.at });
            return vec![CrashAssemblerChange::Created(report)];
        }
        self.recent_signals.push(signal);
        if self.recent_signals.len() > Self::MAXIMUM_RECENT_SIGNALS {
            let excess = self.recent_signals.len() - Self::MAXIMUM_RECENT_SIGNALS;
            self.recent_signals.drain(..excess);
        }
        Vec::new()
    }

    fn ingest_report(
        &mut self,
        system_report: &CrashSystemReport,
        discovery: CrashDiscovery,
    ) -> Vec<CrashAssemblerChange> {
        if !self.known_system_report_ids.insert(system_report.system_report_id.clone())
            || self.is_expected_exit(system_report)
            || self.belongs_to_forgotten(system_report)
        {
            return Vec::new();
        }

        if let Some(index) = self.tracked.iter().rposition(|item| self.matches(system_report, item, true)) {
            let report = &mut self.tracked[index].report;
            Self::apply_report(system_report, report);
            return vec![CrashAssemblerChange::Updated(report.clone())];
        }
        // A second report of the same death (Android writes `data_app_native_crash` and a
        // tombstone): it joins as another source and fills only what is still missing.
        if let Some(index) = self.tracked.iter().rposition(|item| self.matches(system_report, item, false)) {
            let report = &mut self.tracked[index].report;
            Self::attach(system_report, report);
            return vec![CrashAssemblerChange::Updated(report.clone())];
        }
        // The system report of an exit that had no other evidence: one complete crash, born at
        // the exit, carrying both sources.
        let pending = self.pending_exits.iter().rposition(|exit| {
            let probe = Tracked { report: Self::report_for(exit, String::new(), &self.device_id), exited_at: exit.at };
            self.matches(system_report, &probe, true)
        });
        if let Some(index) = pending {
            let exited_at = self.pending_exits[index].at;
            let mut report = self.promote(index);
            if discovery == CrashDiscovery::Live {
                let earliest = exited_at - self.configuration.signal_lookback;
                let latest = exited_at + self.configuration.signal_lateness;
                self.absorb_recent_signals(&mut report, earliest, latest);
            }
            Self::apply_report(system_report, &mut report);
            self.tracked.push(Tracked { report: report.clone(), exited_at });
            return vec![CrashAssemblerChange::Created(report)];
        }

        let mut report = CrashReport::new(
            (self.make_id)(system_report.occurred_at),
            self.device_id.clone(),
            system_report.application_id.clone(),
            system_report.process_name.clone(),
            system_report.pid,
            system_report.process_role,
            discovery,
            CrashKind::Unknown,
            CrashCompleteness::Provisional,
            system_report.occurred_at,
        );
        if discovery == CrashDiscovery::Live {
            let earliest = system_report.occurred_at - self.configuration.signal_lookback;
            let latest = system_report.occurred_at + self.configuration.signal_lateness;
            self.absorb_recent_signals(&mut report, earliest, latest);
        }
        Self::apply_report(system_report, &mut report);
        self.tracked.push(Tracked { report: report.clone(), exited_at: system_report.occurred_at });
        vec![CrashAssemblerChange::Created(report)]
    }

    /// Same process (pid and app or name — never time alone), and a report time that fits
    /// the death.
    fn matches(&self, system_report: &CrashSystemReport, item: &Tracked, provisional_only: bool) -> bool {
        if provisional_only && item.report.completeness != CrashCompleteness::Provisional {
            return false;
        }
        if system_report.pid.is_none() || system_report.pid != item.report.pid {
            return false;
        }
        let same_process = match (&system_report.application_id, &item.report.application_id) {
            (Some(reported), Some(known)) => reported == known,
            _ => system_report.process_name == item.report.process_name,
        };
        same_process
            && system_report.occurred_at >= item.exited_at - self.configuration.report_lead
            && system_report.occurred_at <= item.exited_at + self.configuration.report_lag
    }

    fn signal_belongs(signal: &CrashLogSignal, report: &CrashReport) -> bool {
        let applications = signal.application_id.as_ref().zip(report.application_id.as_ref());
        if let (Some(pid), Some(report_pid)) = (signal.pid, report.pid) {
            return pid == report_pid && applications.is_none_or(|(application, known)| application == known);
        }
        applications.is_some_and(|(application, known)| application == known)
    }

    fn apply_signal(signal: &CrashLogSignal, report: &mut CrashReport) {
        report.kind = report.kind.raised(signal.kind);
        if report.message.is_none() {
            report.message.clone_from(&signal.message);
        }
        if let Some(exception) = &signal.exception {
            report.exception = Some(
                report.exception.as_ref().map_or_else(|| exception.clone(), |known| known.merged(Some(exception))),
            );
        }
        if report.crashed_thread.is_none()
            && let Some(frames) = &signal.frames
        {
            report.crashed_thread = Some(CrashThread::new(None, signal.thread_name.clone(), None, frames.clone()));
        }
        if report.javascript_frames.is_none() {
            report.javascript_frames.clone_from(&signal.javascript_frames);
        }
        if report.application_id.is_none() {
            report.application_id.clone_from(&signal.application_id);
        }
        report.sources.push(signal.source.clone());
    }

    /// What a system report adds whether it is the crash's own or a second one.
    fn fill(system_report: &CrashSystemReport, report: &mut CrashReport) {
        report.kind = report.kind.raised(system_report.kind);
        if report.message.is_none() {
            report.message.clone_from(&system_report.message);
        }
        if let Some(exception) = &system_report.exception {
            report.exception = Some(
                report.exception.as_ref().map_or_else(|| exception.clone(), |known| known.merged(Some(exception))),
            );
        }
    }

    /// Another report of a crash that already has one: adds what is missing, keeps the first
    /// report's identity and thread.
    fn attach(system_report: &CrashSystemReport, report: &mut CrashReport) {
        Self::fill(system_report, report);
        if report.crashed_thread.is_none() {
            report.crashed_thread.clone_from(&system_report.crashed_thread);
        }
        if report.exception_frames.is_none() {
            report.exception_frames.clone_from(&system_report.exception_frames);
        }
        if report.application.is_none() {
            report.application.clone_from(&system_report.application);
        }
        report.sources.push(system_report.source.identified(system_report.system_report_id.clone()));
    }

    fn apply_report(system_report: &CrashSystemReport, report: &mut CrashReport) {
        Self::fill(system_report, report);
        // The system report's thread has the symbols and indexes; a log-carried stack only stands
        // in until it arrives, and the log stays in the sources.
        if system_report.crashed_thread.is_some() {
            report.crashed_thread.clone_from(&system_report.crashed_thread);
        }
        if report.exception_frames.is_none() {
            report.exception_frames.clone_from(&system_report.exception_frames);
        }
        if report.application_id.is_none() {
            report.application_id.clone_from(&system_report.application_id);
        }
        // The report's version wins over the installed app's, read by Trail while it waited.
        if system_report.application.is_some() {
            report.application.clone_from(&system_report.application);
        }
        if report.os_version.is_none() {
            report.os_version.clone_from(&system_report.os_version);
        }
        if report.pid.is_none() {
            report.pid = system_report.pid;
        }
        report.process_role = system_report.process_role;
        report.system_report_id = Some(system_report.system_report_id.clone());
        report.completeness = CrashCompleteness::Complete;
        report.pending_reason = None;
        report.sources.push(system_report.source.identified(system_report.system_report_id.clone()));
    }
}

fn distance(left: SystemTime, right: SystemTime) -> Duration {
    left.duration_since(right).or_else(|_| right.duration_since(left)).unwrap_or_default()
}
