import Foundation
import TrailRuntime

public enum CrashAssemblerChange: Hashable, Sendable {
    case created(CrashReport)
    case updated(CrashReport)

    public var report: CrashReport {
        switch self {
        case let .created(report), let .updated(report): report
        }
    }
}

/// Joins one device's crash evidence into `CrashReport`s. Pure: no I/O, the clock
/// comes in with each call, so the same evidence always gives the same reports.
///
/// An exit alone is not a crash: swiping the app away, `exit(0)` or Android reclaiming a cached
/// process exit the same way, and the host cannot read the exit status of a process it did not
/// start. An exit becomes a crash only with crash evidence — the process's own crash log, Android's
/// crash buffer, or the system report. With a log, the crash is born
/// `provisional` and becomes `complete` when its system report arrives; an exit with no evidence by
/// `reportDeadline` is dropped (`drainDroppedExits`, for the caller to log). Evidence only adds to
/// a crash; nothing already written is rewritten.
public struct CrashAssembler: Sendable {
    public struct Configuration: Hashable, Sendable {
        /// How long a provisional crash waits for its system report before saying it was not found.
        public var reportDeadline: TimeInterval
        /// How far before a death a process's own crash log still belongs to it.
        public var signalLookback: TimeInterval
        /// How far after a death a crash log still belongs to it.
        public var signalLateness: TimeInterval
        /// A system report's own time may precede the observed death by this much (it is the
        /// capture time, taken before the process is reaped)…
        public var reportLead: TimeInterval
        /// …or follow it by this much (Android stamps a dropbox entry when it is added, seconds
        /// after the death under load).
        public var reportLag: TimeInterval
        /// A crash stays matchable (a late report completes it) this long after its death.
        public var retention: TimeInterval

        public init(
            reportDeadline: TimeInterval = 30,
            signalLookback: TimeInterval = 30,
            signalLateness: TimeInterval = 5,
            reportLead: TimeInterval = 60,
            reportLag: TimeInterval = 30,
            retention: TimeInterval = 600
        ) {
            self.reportDeadline = reportDeadline
            self.signalLookback = signalLookback
            self.signalLateness = signalLateness
            self.reportLead = reportLead
            self.reportLag = reportLag
            self.retention = retention
        }

        public static let `default` = Configuration()
    }

    private struct Tracked: Sendable {
        var report: CrashReport
        let exitedAt: Date
    }

    public static let maximumRecentSignals = 64

    public let deviceID: DeviceID
    public let configuration: Configuration
    public private(set) var expectedExits = ExpectedExitBook()

    private let makeID: @Sendable (Date) -> String
    private var knownSystemReportIDs: Set<String>
    private var tracked: [Tracked] = []
    /// Crashes the user deleted while still matchable: later evidence of the same death is
    /// swallowed instead of bringing them back.
    private var forgotten: [Tracked] = []
    /// Exits with no crash evidence yet, oldest first.
    private var pendingExits: [CrashProcessExit] = []
    /// Exits whose deadline passed with no evidence, until the caller drains them.
    private var droppedExits: [CrashProcessExit] = []
    /// When each live process was seen starting, so an exit Trail asked for covers only the
    /// processes that already ran when it asked (a relaunched app that crashes is still a crash).
    private var startedAt: [Int32: Date] = [:]
    private var recentSignals: [CrashLogSignal] = []
    /// Pids whose exit Trail asked for, with when that stops mattering.
    private var expectedPIDs: [Int32: Date] = [:]

    public init(
        deviceID: DeviceID,
        configuration: Configuration = .default,
        knownSystemReportIDs: Set<String> = [],
        makeID: @escaping @Sendable (Date) -> String
    ) {
        self.deviceID = deviceID
        self.configuration = configuration
        self.knownSystemReportIDs = knownSystemReportIDs
        self.makeID = makeID
    }

    // MARK: Expected exits

    public mutating func beginExpectedExit(applicationID: String?, at date: Date) -> ExpectedExitBook.Token {
        expectedExits.begin(applicationID: applicationID, at: date)
    }

    public mutating func settleExpectedExit(
        _ token: ExpectedExitBook.Token,
        at date: Date,
        grace: TimeInterval = ExpectedExitBook.defaultGraceSeconds
    ) {
        expectedExits.settle(token, at: date, grace: grace)
    }

    // MARK: Evidence

    public mutating func ingest(_ evidence: CrashEvidence, now: Date) -> [CrashAssemblerChange] {
        switch evidence {
        case let .processStarted(start):
            startedAt[start.pid] = start.at
            return []
        case .processEnded:
            // The confirmed `processExited` follows; this one only informs actions in flight.
            return []
        case let .processExited(exit): return ingest(exit)
        case let .logSignal(signal): return ingest(signal)
        case let .systemReport(report, discovery): return ingest(report, discovery: discovery)
        }
    }

    /// Provisional crashes past their deadline say so; exits with no evidence by then are dropped;
    /// old state is forgotten.
    public mutating func tick(now: Date) -> [CrashAssemblerChange] {
        let deadline = configuration.reportDeadline
        droppedExits += pendingExits.filter { now >= $0.at.addingTimeInterval(deadline) }
        pendingExits.removeAll { now >= $0.at.addingTimeInterval(deadline) }
        var changes: [CrashAssemblerChange] = []
        for index in tracked.indices {
            let item = tracked[index]
            guard item.report.completeness == .provisional,
                  item.report.pendingReason == .awaitingSystemReport,
                  now >= item.exitedAt.addingTimeInterval(configuration.reportDeadline)
            else { continue }
            tracked[index].report.pendingReason = .systemReportNotFound
            changes.append(.updated(tracked[index].report))
        }
        tracked.removeAll { now > $0.exitedAt.addingTimeInterval(configuration.retention) }
        forgotten.removeAll { now > $0.exitedAt.addingTimeInterval(configuration.retention) }
        recentSignals.removeAll {
            now > $0.at.addingTimeInterval(configuration.signalLookback + configuration.signalLateness)
        }
        expectedPIDs = expectedPIDs.filter { $0.value >= now }
        expectedExits.prune(before: now)
        return changes
    }

    /// The earliest moment a `tick` changes what an observer sees: a pending exit is dropped, or a
    /// provisional crash says its system report was not found. Nil when nothing waits on a
    /// deadline. The housekeeping `tick` also does (forgetting old state) is not a deadline: it
    /// changes nothing visible, so the caller may run it on a long interval.
    public func nextDeadline() -> Date? {
        let pending = pendingExits.map { $0.at.addingTimeInterval(configuration.reportDeadline) }
        let provisional = tracked
            .filter { $0.report.completeness == .provisional && $0.report.pendingReason == .awaitingSystemReport }
            .map { $0.exitedAt.addingTimeInterval(configuration.reportDeadline) }
        return (pending + provisional).min()
    }

    /// Exits dropped since the last call: they ended with no crash evidence by the deadline.
    public mutating func drainDroppedExits() -> [CrashProcessExit] {
        defer { droppedExits.removeAll() }
        return droppedExits
    }

    /// Puts back a tracked crash the caller amended (e.g. a source now kept in the collection),
    /// so the next change carries it. Unknown ids are ignored.
    public mutating func amend(_ report: CrashReport) {
        guard let index = tracked.firstIndex(where: { $0.report.id == report.id }) else { return }
        tracked[index].report = report
    }

    /// The user deleted these crashes: they stop changing, and later evidence of the same death
    /// (a late system report, a log line) is swallowed instead of making them again.
    public mutating func forget(crashIDs: Set<String>) {
        let leaving = tracked.filter { crashIDs.contains($0.report.id) }
        guard !leaving.isEmpty else { return }
        tracked.removeAll { crashIDs.contains($0.report.id) }
        forgotten.append(contentsOf: leaving)
        for item in leaving { knownSystemReportIDs.formUnion(item.report.knownSystemReportIDs) }
    }

    /// Whether `systemReport` is a report of a crash the user deleted (the caller remembers it so
    /// it never comes back from the system's history either).
    public func belongsToForgotten(_ systemReport: CrashSystemReport) -> Bool {
        forgotten.contains { matches(systemReport, $0, provisionalOnly: false) }
    }

    /// Whether `systemReport` is the system's report of an exit Trail asked for (terminate, reset,
    /// relaunch): never a crash, live or later from history (the caller remembers it).
    public func isExpectedExit(_ systemReport: CrashSystemReport) -> Bool {
        guard let pid = systemReport.pid, let until = expectedPIDs[pid] else { return false }
        return systemReport.occurredAt <= until
    }

    /// A crash still matchable by later evidence, by id.
    public func trackedReport(id: String) -> CrashReport? {
        tracked.first { $0.report.id == id }?.report
    }

    private mutating func ingest(_ exit: CrashProcessExit) -> [CrashAssemblerChange] {
        let processStart = startedAt.removeValue(forKey: exit.pid)
        if expectedExits.covers(applicationID: exit.applicationID, processStartedAt: processStart, at: exit.at) {
            expectedPIDs[exit.pid] = exit.at.addingTimeInterval(configuration.reportLead)
            recentSignals.removeAll { $0.pid == exit.pid }
            return []
        }
        // A second notice of the same death (Android's `has died` after the crash log, as late as
        // the report deadline when a "keeps stopping" dialog held the process), or one of a crash
        // the user already deleted.
        let sameDeath: (Tracked) -> Bool = {
            $0.report.pid == exit.pid
                && exit.at >= $0.exitedAt.addingTimeInterval(-self.configuration.signalLateness)
                && exit.at <= $0.exitedAt.addingTimeInterval(max(self.configuration.signalLateness, self.configuration.reportDeadline))
        }
        // The death of a crash a fatal line already made joins it as a source.
        if let index = tracked.lastIndex(where: sameDeath),
           !tracked[index].report.sources.contains(where: { $0.kind == .processExit })
        {
            tracked[index].report.sources.append(exit.source)
            return [.updated(tracked[index].report)]
        }
        if (tracked + forgotten).contains(where: sameDeath) || pendingExits.contains(where: {
            $0.pid == exit.pid && abs($0.at.timeIntervalSince(exit.at)) <= configuration.signalLateness
        }) {
            return []
        }

        // A signal is stamped when its line is read, which can be just after the death the exit
        // reports (the exit itself is noticed later, after the settle). Only a signal naming this
        // pid may be that late; one matched by app alone could be the next process's death.
        let earliest = exit.at.addingTimeInterval(-configuration.signalLookback)
        let latest = exit.at.addingTimeInterval(configuration.signalLateness)
        let probe = Self.report(for: exit, id: "", deviceID: deviceID)
        let belonging = recentSignals.filter { signal in
            signal.at >= earliest
                && signal.at <= (signal.pid == exit.pid ? latest : exit.at)
                && Self.signal(signal, belongsTo: probe)
        }
        // A fatal signal or core dump the platform itself reported (iOS device) is crash evidence: the crash is
        // created now, provisional, and the system report completes it when it lands.
        guard !belonging.isEmpty || exit.isFatal else {
            // No crash evidence yet: a log, the crash buffer or the system report may still come.
            pendingExits.append(exit)
            return []
        }
        var report = Self.report(for: exit, id: makeID(exit.at), deviceID: deviceID)
        for signal in belonging { Self.apply(signal, to: &report) }
        recentSignals.removeAll { signal in belonging.contains(signal) }
        tracked.append(Tracked(report: report, exitedAt: exit.at))
        return [.created(report)]
    }

    /// A provisional live crash from an exit, before any evidence is applied.
    private static func report(for exit: CrashProcessExit, id: String, deviceID: DeviceID) -> CrashReport {
        CrashReport(
            id: id,
            deviceID: deviceID,
            applicationID: exit.applicationID,
            processName: exit.processName,
            pid: exit.pid,
            processRole: .application,
            discovery: .live,
            kind: .unknown,
            completeness: .provisional,
            pendingReason: .awaitingSystemReport,
            occurredAt: exit.at,
            sources: [exit.source]
        )
    }

    /// Promotes a pending exit to a crash now that evidence arrived.
    private mutating func promote(_ index: Int) -> CrashReport {
        let exit = pendingExits.remove(at: index)
        return Self.report(for: exit, id: makeID(exit.at), deviceID: deviceID)
    }

    private mutating func ingest(_ signal: CrashLogSignal) -> [CrashAssemblerChange] {
        if let pid = signal.pid, let until = expectedPIDs[pid], signal.at <= until {
            return []
        }
        let lookback = configuration.signalLookback
        let lateness = configuration.signalLateness
        let belongsToDeath: (Tracked) -> Bool = { item in
            Self.signal(signal, belongsTo: item.report)
                && signal.at >= item.exitedAt.addingTimeInterval(-lookback)
                && signal.at <= item.exitedAt.addingTimeInterval(lateness)
        }
        if forgotten.contains(where: belongsToDeath) { return [] }
        if let index = tracked.lastIndex(where: belongsToDeath) {
            Self.apply(signal, to: &tracked[index].report)
            return [.updated(tracked[index].report)]
        }
        // A crash log right after an exit with no evidence yet (Android's debuggerd block lands
        // seconds after the death) makes it a crash.
        if let index = pendingExits.lastIndex(where: { exit in
            Self.signal(signal, belongsTo: Self.report(for: exit, id: "", deviceID: deviceID))
                && signal.at >= exit.at.addingTimeInterval(-lookback)
                && signal.at <= exit.at.addingTimeInterval(lateness)
        }) {
            let exitedAt = pendingExits[index].at
            var report = promote(index)
            Self.apply(signal, to: &report)
            tracked.append(Tracked(report: report, exitedAt: exitedAt))
            return [.created(report)]
        }
        // A fatal line is the crash itself: the death may be held back (Android's "keeps
        // stopping" dialog keeps the process alive), and the action that caused it must hear now.
        if signal.isFatal, let pid = signal.pid {
            var report = CrashReport(
                id: makeID(signal.at),
                deviceID: deviceID,
                applicationID: signal.applicationID,
                processName: signal.processName ?? signal.applicationID ?? "pid \(pid)",
                pid: pid,
                // A fatal that names neither a package nor a process is not an app's: a shell
                // tool that ran on the device (`uiautomator`, `am`) prints `PID:` with no
                // `Process:` line. Counting it as an app crash would fail the next action of
                // whichever app the agent is driving. The system report can still upgrade it.
                processRole: signal.applicationID == nil && signal.processName == nil ? .system : .application,
                discovery: .live,
                kind: .unknown,
                completeness: .provisional,
                pendingReason: .awaitingSystemReport,
                occurredAt: signal.at,
                sources: []
            )
            Self.apply(signal, to: &report)
            tracked.append(Tracked(report: report, exitedAt: signal.at))
            return [.created(report)]
        }
        recentSignals.append(signal)
        if recentSignals.count > Self.maximumRecentSignals {
            recentSignals.removeFirst(recentSignals.count - Self.maximumRecentSignals)
        }
        return []
    }

    private mutating func ingest(_ systemReport: CrashSystemReport, discovery: CrashDiscovery) -> [CrashAssemblerChange] {
        guard !knownSystemReportIDs.contains(systemReport.systemReportID) else { return [] }
        knownSystemReportIDs.insert(systemReport.systemReportID)

        if let pid = systemReport.pid, let until = expectedPIDs[pid], systemReport.occurredAt <= until {
            return []
        }
        if belongsToForgotten(systemReport) { return [] }

        if let index = tracked.lastIndex(where: { matches(systemReport, $0, provisionalOnly: true) }) {
            Self.apply(systemReport, to: &tracked[index].report)
            return [.updated(tracked[index].report)]
        }
        // A second report of the same death (Android writes `data_app_native_crash` and a
        // tombstone): it joins as another source and fills only what is still missing.
        if let index = tracked.lastIndex(where: { matches(systemReport, $0, provisionalOnly: false) }) {
            Self.attach(systemReport, to: &tracked[index].report)
            return [.updated(tracked[index].report)]
        }
        // The system report of an exit that had no other evidence: one complete crash, born at
        // the exit, carrying both sources.
        if let index = pendingExits.lastIndex(where: { exit in
            matches(systemReport, Tracked(report: Self.report(for: exit, id: "", deviceID: deviceID), exitedAt: exit.at), provisionalOnly: true)
        }) {
            let exitedAt = pendingExits[index].at
            var report = promote(index)
            if discovery == .live {
                let earliest = exitedAt.addingTimeInterval(-configuration.signalLookback)
                let latest = exitedAt.addingTimeInterval(configuration.signalLateness)
                let belonging = recentSignals.filter { signal in
                    signal.at >= earliest && signal.at <= latest && Self.signal(signal, belongsTo: report)
                }
                for signal in belonging { Self.apply(signal, to: &report) }
                recentSignals.removeAll { signal in belonging.contains(signal) }
            }
            Self.apply(systemReport, to: &report)
            tracked.append(Tracked(report: report, exitedAt: exitedAt))
            return [.created(report)]
        }

        var report = CrashReport(
            id: makeID(systemReport.occurredAt),
            deviceID: deviceID,
            applicationID: systemReport.applicationID,
            processName: systemReport.processName,
            pid: systemReport.pid,
            processRole: systemReport.processRole,
            discovery: discovery,
            kind: .unknown,
            completeness: .provisional,
            occurredAt: systemReport.occurredAt
        )
        if discovery == .live {
            let earliest = systemReport.occurredAt.addingTimeInterval(-configuration.signalLookback)
            let latest = systemReport.occurredAt.addingTimeInterval(configuration.signalLateness)
            let belonging = recentSignals.filter { signal in
                signal.at >= earliest && signal.at <= latest && Self.signal(signal, belongsTo: report)
            }
            for signal in belonging { Self.apply(signal, to: &report) }
            recentSignals.removeAll { signal in belonging.contains(signal) }
        }
        Self.apply(systemReport, to: &report)
        tracked.append(Tracked(report: report, exitedAt: systemReport.occurredAt))
        return [.created(report)]
    }

    /// Same process (pid and app or name — never time alone), and a report time that fits
    /// the death.
    private func matches(_ systemReport: CrashSystemReport, _ item: Tracked, provisionalOnly: Bool) -> Bool {
        guard !provisionalOnly || item.report.completeness == .provisional,
              let pid = systemReport.pid, pid == item.report.pid
        else { return false }
        let sameProcess = if let reported = systemReport.applicationID, let known = item.report.applicationID {
            reported == known
        } else {
            systemReport.processName == item.report.processName
        }
        guard sameProcess else { return false }
        let earliest = item.exitedAt.addingTimeInterval(-configuration.reportLead)
        let latest = item.exitedAt.addingTimeInterval(configuration.reportLag)
        return systemReport.occurredAt >= earliest && systemReport.occurredAt <= latest
    }

    private static func signal(_ signal: CrashLogSignal, belongsTo report: CrashReport) -> Bool {
        if let pid = signal.pid, let reportPID = report.pid {
            guard pid == reportPID else { return false }
            if let application = signal.applicationID, let known = report.applicationID {
                return application == known
            }
            return true
        }
        if let application = signal.applicationID, let known = report.applicationID {
            return application == known
        }
        return false
    }

    static func apply(_ signal: CrashLogSignal, to report: inout CrashReport) {
        report.kind = report.kind.raised(to: signal.kind)
        if report.message == nil { report.message = signal.message }
        if let exception = signal.exception {
            report.exception = report.exception?.merged(with: exception) ?? exception
        }
        if report.crashedThread == nil, let frames = signal.frames {
            report.crashedThread = CrashThread(name: signal.threadName, frames: frames)
        }
        if report.javascriptFrames == nil { report.javascriptFrames = signal.javascriptFrames }
        if report.applicationID == nil { report.applicationID = signal.applicationID }
        report.sources.append(signal.source)
    }

    /// Another report of a crash that already has one: adds what is missing, keeps the first
    /// report's identity and thread.
    static func attach(_ systemReport: CrashSystemReport, to report: inout CrashReport) {
        report.kind = report.kind.raised(to: systemReport.kind)
        if report.message == nil { report.message = systemReport.message }
        if let exception = systemReport.exception {
            report.exception = report.exception?.merged(with: exception) ?? exception
        }
        if report.crashedThread == nil { report.crashedThread = systemReport.crashedThread }
        if report.exceptionFrames == nil { report.exceptionFrames = systemReport.exceptionFrames }
        if report.application == nil { report.application = systemReport.application }
        report.sources.append(systemReport.source.identified(as: systemReport.systemReportID))
    }

    static func apply(_ systemReport: CrashSystemReport, to report: inout CrashReport) {
        report.kind = report.kind.raised(to: systemReport.kind)
        if report.message == nil { report.message = systemReport.message }
        if let exception = systemReport.exception {
            report.exception = report.exception?.merged(with: exception) ?? exception
        }
        // The system report's thread has the symbols and indexes; a log-carried stack only stands
        // in until it arrives, and the log stays in the sources.
        if let thread = systemReport.crashedThread { report.crashedThread = thread }
        if report.exceptionFrames == nil { report.exceptionFrames = systemReport.exceptionFrames }
        if report.applicationID == nil { report.applicationID = systemReport.applicationID }
        // The report's version wins over the installed app's, read by Trail while it waited.
        if let application = systemReport.application { report.application = application }
        if report.osVersion == nil { report.osVersion = systemReport.osVersion }
        if report.pid == nil { report.pid = systemReport.pid }
        report.processRole = systemReport.processRole
        report.systemReportID = systemReport.systemReportID
        report.completeness = .complete
        report.pendingReason = nil
        report.sources.append(systemReport.source.identified(as: systemReport.systemReportID))
    }
}
