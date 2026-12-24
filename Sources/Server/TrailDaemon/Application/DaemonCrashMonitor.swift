import Foundation
import Synchronization
import TrailRuntime
import TrailTools

/// A finished action that may have killed its app: after acting it found the app gone (its
/// synchronization failed because the app was not running or not in front). A signal crash on
/// iOS keeps the process suspended while the system writes the report, so the screen reads
/// `application_not_running` before the process ends (measured on iOS 27.2). Other failures
/// (stream restart, stale session, a read error) do not wait.
protocol DaemonCrashGuardedOutcome {
    var lostSightOfApplication: Bool { get }
}

extension SynchronizationResult: DaemonCrashGuardedOutcome {
    var lostSightOfApplication: Bool {
        guard terminal == .failed, let failureCode else { return false }
        return failureCode == .applicationNotRunning || failureCode == .applicationNotForeground
    }
}

extension ActionReceipt: DaemonCrashGuardedOutcome {
    var lostSightOfApplication: Bool { synchronization?.lostSightOfApplication == true }
}

/// What finished first in an action raced against a crash.
/// Runs an operation so that cancelling the caller returns at once, even when the operation does
/// not stop on cancellation (an Android settle polls until its own deadline): the operation is
/// cancelled and left to end on its own. A task group waits for every child, so without this a
/// crash that already decided the answer would still wait for the operation's timeout.
enum DaemonAbandonOnCancel {
    private struct Slot<Value: Sendable>: Sendable {
        var continuation: CheckedContinuation<Value, any Error>?
        var cancelled = false
    }

    static func run<Value: Sendable>(_ operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let slot = Mutex(Slot<Value>())
        let work = Task { try await operation() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, any Error>) in
                let alreadyCancelled = slot.withLock { state -> Bool in
                    if state.cancelled { return true }
                    state.continuation = continuation
                    return false
                }
                if alreadyCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                Task {
                    let result = await work.result
                    let waiting = slot.withLock { state in
                        defer { state.continuation = nil }
                        return state.continuation
                    }
                    waiting?.resume(with: result)
                }
            }
        } onCancel: {
            work.cancel()
            let waiting = slot.withLock { state in
                state.cancelled = true
                defer { state.continuation = nil }
                return state.continuation
            }
            waiting?.resume(throwing: CancellationError())
        }
    }
}

enum DaemonCrashRaceOutcome<Value: Sendable>: Sendable {
    case finished(Value)
    case failed(any Error)
    case crashed(CrashReport)
    case graceOver
    case noCrash
}

/// The traild's crash capture: one watch per started device, the collection on
/// disk, the exits Trail asked for, and the crash an action or wait runs into.
///
/// Every surface (CLI, MCP, Desktop) goes through here, so all see the same crashes and the same
/// `application_crashed` answer.
actor DaemonCrashMonitor {
    typealias ApplicationsLookup = @Sendable (DeviceID) async -> [InstalledApplication]
    /// The Session generations of a device (the Runtime's `sessionGenerations`): creates nothing.
    typealias GenerationsSource = @Sendable (DeviceID) -> AsyncStream<SessionGenerationEvent>

    static let logger = TrailLogger(.daemon, "crashes")
    /// The longest the deadline timer sleeps: only housekeeping (forgetting old state, which no
    /// observer sees) runs on it. Every deadline that changes what an observer sees has its own
    /// wake-up (`CrashAssembler.nextDeadline`).
    static let housekeepingInterval: Duration = .seconds(30)
    /// The shortest sleep, so a deadline already past (or a host clock that jumped) cannot spin.
    static let minimumTimerSleep: Duration = .milliseconds(20)
    /// An action that failed on its own still answers with the crash if it lands this soon: the
    /// screen often notices the app is gone before the host's exit notice is read.
    static let errorGraceNanoseconds: UInt64 = 500_000_000
    /// An action that finished while its app's process ended waits this long for the crash
    /// evidence before answering: a signal crash has no log line, and its report lands 0.7–1.6 s
    /// after the death (measured on iOS 26.2/27.2 and Android 16). Past it, the crash fails the
    /// next action instead, as before.
    static let deathGraceNanoseconds: UInt64 = 2_000_000_000
    /// How long a process end is remembered for the actions in flight.
    static let deathMemory: TimeInterval = 60
    static let maximumReadWait: Duration = .seconds(30)
    static let maximumDetailMessageBytes = 512
    /// A crash nobody heard about stops failing the next action after this long.
    static let noticeLifetime: TimeInterval = 300

    private struct Notice: Sendable {
        let crashID: String
        let applicationID: String?
        let occurredAt: Date
        /// The host's clock when the crash was known: expiry never compares against a device's
        /// clock (Android stamps reports in its own time).
        let noticedAt: Date
    }

    private struct Death: Sendable {
        let pid: Int32
        let applicationID: String?
        /// When the process ended (the host's clock at the platform's notice), not when the
        /// evidence was read: the iOS watcher sends the same end twice, 0.3 s apart.
        let endedAt: Date
        /// An end the watcher saw on a process it armed as a user app (iOS `processEnded`): with no
        /// app read, it may still be the action's. Android reports every process, so an unknown
        /// app there never counts.
        let mayBeAnyUserApp: Bool
    }

    private struct Watch {
        var assembler: CrashAssembler
        var task: Task<Void, Never>?
        /// Wakes the deadline timer when evidence may have brought an earlier deadline.
        var rearm: AsyncStream<Void>.Continuation?
        /// Live crashes of user apps no action has answered with yet (crash between commands).
        var notices: [Notice] = []
        /// Processes that ended lately, crash or not, stamped with the host's clock: what tells an
        /// action that finished whether its app died meanwhile.
        var deaths: [Death] = []
        /// When each app's process last started: a crash older than its app's latest start is
        /// no longer what an action meets.
        var lastStarts: [String: Date] = [:]
        /// The installed apps' versions, kept so a crash is born with its app's version: read when
        /// the watch opens and again once per opening of a user app (a reinstall starts it).
        var installedVersions: [String: CrashApplicationInfo] = [:]
        /// The apps the platform ships (Android's non-third-party packages, iOS's non-User apps):
        /// their crashes are the system's, never what a user-app action meets.
        var systemApplications: Set<String> = []
        /// When those versions were last asked for: Android starts system processes often, and a
        /// read is a few adb calls.
        var versionsAskedAt: Date?
        /// User apps running now whose version was already read for this run: a process of the
        /// same app starting again before it ends reads nothing.
        var versionReadForRun: Set<String> = []
        /// Where the installed apps come from while a Session generation lives (passive watch only):
        /// read through that generation's access, never by opening a Session. Nil: `applications`.
        var generationApplications: (@Sendable () async -> [InstalledApplication])?
    }

    private struct CrashWaiter {
        let deviceID: DeviceID
        /// Nil: a crash of any user app.
        let applicationID: String?
        let after: Date
        let continuation: CheckedContinuation<CrashReport?, Never>
    }

    private struct SettleWaiter {
        let crashID: String
        let continuation: CheckedContinuation<Void, Never>
    }

    private let store: DaemonCrashStore
    private let providers: [DeviceNamespace: any CrashEvidenceProvider]
    private let applications: ApplicationsLookup
    private let generations: GenerationsSource?
    private let configuration: CrashAssembler.Configuration
    private let clock: @Sendable () -> Date
    /// Times the graces after an action, the wait of a read for its report and the reopen of a
    /// generation's watch. The deadline timer and the reopen of a watch outside a Session stay on
    /// the host clock (`clock`, `Task.sleep`).
    private let graceClock: any RuntimeClock
    /// Evidence handled so far, history included: a signal that what was sent has been taken in.
    private(set) var ingestedEvidenceCount = 0
    private var isShutDown = false
    private var ingestWaiters: [(atLeast: Int, continuation: CheckedContinuation<Void, Never>)] = []

    private var watches: [DeviceID: Watch] = [:]
    private var crashWaiters: [UUID: CrashWaiter] = [:]
    private var settleWaiters: [UUID: SettleWaiter] = [:]
    private var observers: [UUID: AsyncStream<CrashAssemblerChange>.Continuation] = [:]
    private var expiry: Task<Void, Never>?

    private static let longestReopenBackoff: Duration = .seconds(30)

    /// How often crashes older than the retention are deleted while the daemon runs.
    static let expiryInterval: Duration = .seconds(3_600)

    init(
        store: DaemonCrashStore,
        providers: [any CrashEvidenceProvider],
        applications: @escaping ApplicationsLookup,
        configuration: CrashAssembler.Configuration = .default,
        clock: @escaping @Sendable () -> Date = { Date() },
        graceClock: any RuntimeClock = ContinuousRuntimeClock(),
        generations: GenerationsSource? = nil
    ) {
        self.generations = generations
        self.store = store
        var indexed: [DeviceNamespace: any CrashEvidenceProvider] = [:]
        for provider in providers { indexed[provider.namespace] = provider }
        self.providers = indexed
        self.applications = applications
        self.configuration = configuration
        self.clock = clock
        self.graceClock = graceClock
    }

    // MARK: Device lifecycle

    /// Watches exactly `devices` (the started devices this daemon owns, `DaemonApplication`): a
    /// watch starts, reading the device's history, when one joins and stops when one leaves.
    func watch(only devices: Set<DeviceID>) {
        for deviceID in devices where watches[deviceID] == nil { watch(deviceID) }
        for deviceID in watches.keys where !devices.contains(deviceID) { unwatch(deviceID) }
    }

    func watch(_ deviceID: DeviceID) {
        guard watches[deviceID] == nil else { return }
        guard let provider = providers[deviceID.namespace] else {
            Self.logger.debug("No crash watcher for this platform", ["device": .public(deviceID)])
            return
        }
        let assembler = CrashAssembler(
            deviceID: deviceID,
            configuration: configuration,
            knownSystemReportIDs: store.knownSystemReportIDs(deviceID: deviceID),
            makeID: { DaemonCrashStore.makeID(at: $0) }
        )
        if provider.requiresSession {
            // A physical device: follow the Runtime's generations. No Session of our own, no lease.
            guard let generations else {
                Self.logger.debug("No Session generations for a crash watcher that needs them", ["device": .public(deviceID)])
                return
            }
            watches[deviceID] = Watch(assembler: assembler)
            watches[deviceID]?.task = Task { [weak self] in
                await self?.follow(generations(deviceID), deviceID: deviceID, provider: provider)
            }
            return
        }
        watches[deviceID] = Watch(assembler: assembler)
        watches[deviceID]?.task = Task { [weak self] in
            await self?.run(deviceID: deviceID, provider: provider)
        }
    }

    func unwatch(_ deviceID: DeviceID) {
        guard let watch = watches.removeValue(forKey: deviceID) else { return }
        watch.task?.cancel()
        for (id, waiter) in crashWaiters where waiter.deviceID == deviceID {
            crashWaiters[id] = nil
            waiter.continuation.resume(returning: nil)
        }
    }

    func shutdown() {
        expiry?.cancel()
        for deviceID in watches.keys { unwatch(deviceID) }
        for observer in observers.values { observer.finish() }
        observers.removeAll()
        for waiter in settleWaiters.values { waiter.continuation.resume() }
        settleWaiters.removeAll()
        isShutDown = true
        for waiter in ingestWaiters { waiter.continuation.resume() }
        ingestWaiters.removeAll()
    }

    /// Returns once `count` pieces of evidence have been handled (the one a test sent last is taken
    /// in), so a test acts after the monitor knows, with no sleep to guess it.
    func waitUntilIngested(atLeast count: Int) async {
        guard !isShutDown, ingestedEvidenceCount < count else { return }
        await withCheckedContinuation { ingestWaiters.append((count, $0)) }
    }

    nonisolated private func sleep(_ duration: Duration) async throws {
        try await graceClock.sleep(for: duration)
    }

    /// Opens the watch, reads the history, then consumes evidence until the watch ends; reopens
    /// with backoff while the device is still watched.
    private func run(deviceID: DeviceID, provider: any CrashEvidenceProvider) async {
        var backoff: Duration = .seconds(1)
        while !Task.isCancelled {
            let target = CrashWatchTarget(deviceID: deviceID, applications: await applications(deviceID))
            remember(target.applications, deviceID: deviceID)
            do {
                try await consume(deviceID: deviceID, provider: provider, target: target) {
                    backoff = .seconds(1)
                }
            } catch is CancellationError {
                return
            } catch {
                Self.logger.debug(
                    "Crash watch ended; reopening",
                    ["device": .public(deviceID), "error": .error(error)]
                )
            }
            do {
                try await Task.sleep(for: backoff)
            } catch {
                return
            }
            backoff = min(backoff * 2, .seconds(30))
        }
    }

    /// One watch per Session generation: `.ready` opens it through the generation's passive
    /// access, `.ending` closes it before the Session's teardown. A watch that does not
    /// open, or that breaks, is opened again until the generation ends; the history catches up.
    private func follow(
        _ events: AsyncStream<SessionGenerationEvent>,
        deviceID: DeviceID,
        provider: any CrashEvidenceProvider
    ) async {
        var current: (sessionID: String, generation: UInt64, task: Task<Void, Never>)?
        for await event in events {
            switch event {
            case let .ready(access):
                if let previous = current {
                    previous.task.cancel()
                    await previous.task.value
                }
                let task = Task<Void, Never> { [weak self] in
                    guard let self else { return }
                    await self.watchGeneration(access, deviceID: deviceID, provider: provider)
                }
                current = (access.sessionID, access.generation, task)
            case let .ending(sessionID, generation):
                guard let active = current, active.sessionID == sessionID, active.generation == generation else {
                    continue
                }
                active.task.cancel()
                await active.task.value
                current = nil
                watches[deviceID]?.generationApplications = nil
            }
        }
        // The Runtime closed the stream, or this watch was stopped.
        if let active = current {
            active.task.cancel()
            await active.task.value
        }
        watches[deviceID]?.generationApplications = nil
    }

    private func watchGeneration(
        _ access: PassiveSessionAccess,
        deviceID: DeviceID,
        provider: any CrashEvidenceProvider
    ) async {
        let probe = CrashWatchTarget(deviceID: deviceID, session: access)
        let lookup: @Sendable () async -> [InstalledApplication] = {
            do {
                return try await provider.installedApplications(probe)
            } catch {
                Self.logger.debug(
                    "Crash capture has no application list",
                    ["device": .public(deviceID), "error": .error(error)]
                )
                return []
            }
        }
        watches[deviceID]?.generationApplications = lookup
        let installed = await lookup()
        guard !Task.isCancelled else { return }
        remember(installed, deviceID: deviceID)
        let target = CrashWatchTarget(deviceID: deviceID, applications: installed, session: access)
        var backoff: Duration = .seconds(1)
        while !Task.isCancelled {
            var openedAt: UInt64?
            do {
                try await consume(deviceID: deviceID, provider: provider, target: target) {
                    openedAt = graceClock.now()
                }
            } catch is CancellationError {
                return
            } catch {
                Self.logger.debug(
                    "Crash watch of a Session generation ended",
                    ["device": .public(deviceID), "generation": .public(access.generation), "error": .error(error)]
                )
            }
            // Only a watch that held starts the backoff over: one that opens and breaks at once is
            // as good as one that does not open.
            if let openedAt, Duration.nanoseconds(graceClock.now() &- openedAt) >= Self.longestReopenBackoff {
                backoff = .seconds(1)
            }
            do {
                try await sleep(backoff)
            } catch {
                // The generation is ending, or the device is no longer watched.
                return
            }
            backoff = min(backoff * 2, Self.longestReopenBackoff)
        }
    }

    /// Opens the watch of `target`, reads the history and consumes evidence until the watch ends
    /// (its stream finishes, it fails or the task is cancelled).
    private func consume(
        deviceID: DeviceID,
        provider: any CrashEvidenceProvider,
        target: CrashWatchTarget,
        opened: () -> Void
    ) async throws {
        // Live first, then history: a report landing in between is read twice and the
        // assembler keeps one (dedup by system report id).
        let subscription = try await provider.watch(target)
        opened()
        let (rearmSignals, rearm) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        watches[deviceID]?.rearm = rearm
        defer {
            watches[deviceID]?.rearm = nil
            rearm.finish()
        }
        do {
            for report in try await provider.history(target) {
                ingest(.systemReport(report, discovery: .history), deviceID: deviceID)
            }
        } catch {
            Self.logger.debug(
                "Crash history unreadable",
                ["device": .public(deviceID), "error": .error(error)]
            )
        }
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { [weak self] in
                    for try await evidence in subscription.events {
                        await self?.ingest(evidence, deviceID: deviceID)
                    }
                }
                group.addTask { [weak self] in
                    await self?.runDeadlineTimer(deviceID: deviceID, rearm: rearm, signals: rearmSignals)
                }
                _ = try await group.next()
                group.cancelAll()
            }
        } catch {
            await subscription.close()
            throw error
        }
        await subscription.close()
    }

    /// The installed apps of `deviceID`: through the live Session generation's passive access when
    /// the watch follows one, else the daemon's lookup (which opens a Session for a platform that
    /// needs none, never for one that requires it).
    private func lookupApplications(deviceID: DeviceID) async -> [InstalledApplication] {
        guard let watch = watches[deviceID] else { return [] }
        if let generationApplications = watch.generationApplications { return await generationApplications() }
        if let provider = providers[deviceID.namespace], provider.requiresSession { return [] }
        return await applications(deviceID)
    }

    // MARK: Retention

    /// The oldest a crash may have happened and still be in the collection.
    private var retentionCutoff: Date {
        clock().addingTimeInterval(-DaemonCrashStore.retention)
    }

    /// Deletes the expired crashes now and then every `expiryInterval`. Idempotent.
    func startExpiry() {
        guard expiry == nil else { return }
        expireOldCrashes()
        expiry = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: Self.expiryInterval)
                } catch {
                    return
                }
                await self?.expireOldCrashes()
            }
        }
    }

    func expireOldCrashes() {
        do {
            let expired = try store.expire(before: retentionCutoff)
            forget(expired)
            if !expired.isEmpty {
                Self.logger.debug("Expired crashes deleted", ["count": .public(expired.count)])
            }
        } catch {
            Self.logger.debug(
                "Crash expiry failed",
                ["error.type": .type(of: error)]
            )
        }
    }

    // MARK: Evidence → collection

    func ingest(_ evidence: CrashEvidence, deviceID: DeviceID) {
        defer {
            ingestedEvidenceCount += 1
            let ready = ingestWaiters.filter { $0.atLeast <= ingestedEvidenceCount }
            ingestWaiters.removeAll { $0.atLeast <= ingestedEvidenceCount }
            for waiter in ready { waiter.continuation.resume() }
        }
        guard var watch = watches[deviceID] else { return }
        // Evidence may bring an earlier deadline (an exit waiting for its report): the timer
        // recomputes its sleep.
        defer { watches[deviceID]?.rearm?.yield() }
        // A system report older than the retention would enter only to be deleted at the next
        // expiry: history skips it.
        if case let .systemReport(report, .history) = evidence, report.occurredAt < retentionCutoff {
            return
        }
        if case let .systemReport(report, _) = evidence,
           watch.assembler.belongsToForgotten(report) || watch.assembler.isExpectedExit(report)
        {
            // A late report of a crash the user deleted, or of an exit Trail asked for:
            // remembered so history never revives it.
            do {
                try store.forget(systemReportIDs: [report.systemReportID], deviceID: deviceID)
            } catch {
                Self.logger.debug(
                    "Forgotten crash report not remembered",
                    ["device": .public(deviceID), "error.type": .type(of: error)]
                )
            }
        }
        let changes = watch.assembler.ingest(evidence, now: clock())
        switch evidence {
        case let .processEnded(exit), let .processExited(exit):
            let now = clock()
            watch.deaths.removeAll { now > $0.endedAt.addingTimeInterval(Self.deathMemory) }
            if !watch.deaths.contains(where: { $0.pid == exit.pid && $0.endedAt == exit.at }) {
                var mayBeAnyUserApp = false
                if case .processEnded = evidence { mayBeAnyUserApp = true }
                watch.deaths.append(Death(
                    pid: exit.pid,
                    applicationID: exit.applicationID,
                    endedAt: exit.at,
                    mayBeAnyUserApp: mayBeAnyUserApp
                ))
            }
        default:
            break
        }
        if case let .processStarted(start) = evidence, let applicationID = start.applicationID {
            // The app runs again: a crash nobody heard about is no longer what an action meets.
            watch.notices.removeAll { $0.applicationID == applicationID }
            watch.lastStarts[applicationID] = max(watch.lastStarts[applicationID] ?? start.at, start.at)
        }
        var systemReport: CrashSystemReport?
        if case let .systemReport(report, _) = evidence { systemReport = report }
        // What observers and waiters get: the report as written, with its kept copy.
        var published: [CrashAssemblerChange] = []
        for change in changes {
            var report = change.report
            // A log line or an exit cannot tell a preinstalled app from the user's (and Android's
            // dropbox files GMS as `data_app_crash`): the installed list can.
            if report.processRole == .application, let applicationID = report.applicationID,
               watch.systemApplications.contains(applicationID)
            {
                report.processRole = .system
                watch.assembler.amend(report)
            }
            if case .created = change, report.application == nil, let applicationID = report.applicationID,
               let installed = watch.installedVersions[applicationID]
            {
                report.application = installed
                watch.assembler.amend(report)
            }
            if let systemReport, let attachment = systemReport.attachment,
               let index = report.sources.lastIndex(where: { $0.systemReportID == systemReport.systemReportID && $0.file == nil })
            {
                do {
                    let file = try store.keep(attachment, crashID: report.id)
                    report.sources[index] = report.sources[index].keptAs(file)
                    watch.assembler.amend(report)
                } catch {
                    Self.logger.debug(
                        "Crash report source not kept",
                        ["crash": .id(report.id), "error.type": .type(of: error)]
                    )
                }
            }
            persist(report)
            switch change {
            case .created: published.append(.created(report))
            case .updated: published.append(.updated(report))
            }
            if case .created = change, report.discovery == .live, report.processRole == .application,
               !Self.relaunched(since: report, lastStarts: watch.lastStarts)
            {
                watch.notices.append(Notice(
                    crashID: report.id,
                    applicationID: report.applicationID,
                    occurredAt: report.occurredAt,
                    noticedAt: clock()
                ))
            }
        }
        watches[deviceID] = watch
        for change in published { publish(change, deviceID: deviceID) }
        for case let .created(report) in published { completeVersion(of: report, deviceID: deviceID) }
        noteRun(of: evidence, deviceID: deviceID)
    }

    private func remember(_ applications: [InstalledApplication], deviceID: DeviceID) {
        guard watches[deviceID] != nil else { return }
        var versions: [String: CrashApplicationInfo] = [:]
        for application in applications where application.version != nil || application.build != nil {
            versions[application.applicationID] = CrashApplicationInfo(version: application.version, build: application.build)
        }
        watches[deviceID]?.installedVersions = versions
        watches[deviceID]?.systemApplications = Set(applications.filter(\.isSystem).map(\.applicationID))
    }

    /// Reads the installed versions once per opening of a user app: its first process start reads,
    /// its exit forgets, so the next opening (a reinstall included) reads again.
    private func noteRun(of evidence: CrashEvidence, deviceID: DeviceID) {
        switch evidence {
        case let .processStarted(start):
            guard let applicationID = start.applicationID,
                  let watch = watches[deviceID],
                  !watch.systemApplications.contains(applicationID),
                  !watch.versionReadForRun.contains(applicationID)
            else { return }
            // Marked only when a read starts: a start inside the rate limit tries again next time.
            if refreshVersions(deviceID: deviceID) {
                watches[deviceID]?.versionReadForRun.insert(applicationID)
            }
        case let .processExited(exit), let .processEnded(exit):
            guard let applicationID = exit.applicationID else { return }
            watches[deviceID]?.versionReadForRun.remove(applicationID)
        case .logSignal, .systemReport:
            return
        }
    }

    /// At most one read per this many seconds per device.
    static let versionRefreshInterval: TimeInterval = 10

    /// Starts a read of the installed versions; `false` when the rate limit (or a gone watch) skipped it.
    @discardableResult
    private func refreshVersions(deviceID: DeviceID) -> Bool {
        let now = clock()
        guard let watch = watches[deviceID] else { return false }
        if let asked = watch.versionsAskedAt, now.timeIntervalSince(asked) < Self.versionRefreshInterval { return false }
        watches[deviceID]?.versionsAskedAt = now
        Task { [weak self] in
            guard let installed = await self?.lookupApplications(deviceID: deviceID) else { return }
            await self?.remember(installed, deviceID: deviceID)
        }
        return true
    }

    /// A live crash born without a version (an app not seen yet: installed and crashing before
    /// the refresh) takes the installed app's, read off the response path; the system report's
    /// version, when it comes, replaces it.
    private func completeVersion(of report: CrashReport, deviceID: DeviceID) {
        guard report.application == nil, report.discovery == .live, let applicationID = report.applicationID else { return }
        Task { [weak self] in
            let installed = await self?.lookupApplications(deviceID: deviceID).first { $0.applicationID == applicationID }
            guard let installed, installed.version != nil || installed.build != nil else { return }
            await self?.apply(
                CrashApplicationInfo(version: installed.version, build: installed.build),
                toCrash: report.id,
                deviceID: deviceID
            )
        }
    }

    private func apply(_ application: CrashApplicationInfo, toCrash crashID: String, deviceID: DeviceID) {
        guard var watch = watches[deviceID], var report = watch.assembler.trackedReport(id: crashID),
              report.application == nil
        else { return }
        report.application = application
        watch.assembler.amend(report)
        watches[deviceID] = watch
        persist(report)
        publish(.updated(report), deviceID: deviceID)
    }

    /// Sleeps until the watch's next real deadline (or the housekeeping interval), runs the tick,
    /// and sleeps again. Evidence that may bring an earlier deadline wakes it through `signals`.
    /// Returns when the watch ends (its stream finishes or the task is cancelled).
    private func runDeadlineTimer(
        deviceID: DeviceID,
        rearm: AsyncStream<Void>.Continuation,
        signals: AsyncStream<Void>
    ) async {
        var timer: Task<Void, Never>?
        defer { timer?.cancel() }
        func schedule() {
            timer?.cancel()
            let wait = timerSleep(deviceID: deviceID)
            timer = Task { [weak self] in
                do {
                    try await Task.sleep(for: wait)
                } catch {
                    return // Re-armed or the watch ended: a newer timer (or none) takes over.
                }
                await self?.deadlineReached(deviceID: deviceID, rearm: rearm)
            }
        }
        schedule()
        for await _ in signals { schedule() }
    }

    private func deadlineReached(deviceID: DeviceID, rearm: AsyncStream<Void>.Continuation) {
        tick(deviceID: deviceID)
        rearm.yield()
    }

    /// How long to sleep from now: until the assembler's next deadline, never past the
    /// housekeeping interval and never below `minimumTimerSleep`.
    func timerSleep(deviceID: DeviceID) -> Duration {
        var wait = Self.housekeepingInterval
        if let deadline = watches[deviceID]?.assembler.nextDeadline() {
            let seconds = deadline.timeIntervalSince(clock())
            wait = min(wait, .seconds(max(seconds, 0)))
        }
        return max(wait, Self.minimumTimerSleep)
    }

    func tick(deviceID: DeviceID) {
        guard var watch = watches[deviceID] else { return }
        let now = clock()
        let changes = watch.assembler.tick(now: now)
        for exit in watch.assembler.drainDroppedExits() {
            Self.logger.debug(
                "Process exit without crash evidence dropped",
                [
                    "device": .public(deviceID),
                    "pid": .public(exit.pid),
                    "app": .hash(exit.applicationID ?? "-"),
                ]
            )
        }
        watch.notices.removeAll { now > $0.noticedAt.addingTimeInterval(Self.noticeLifetime) }
        watches[deviceID] = watch
        for change in changes {
            persist(change.report)
            publish(change, deviceID: deviceID)
        }
    }

    private func persist(_ report: CrashReport) {
        do {
            try store.write(report)
        } catch {
            Self.logger.debug(
                "Crash not written",
                ["crash": .id(report.id), "error.type": .type(of: error)]
            )
        }
    }

    /// Whether the crash's app started again after it: the crash is past news then.
    private static func relaunched(since report: CrashReport, lastStarts: [String: Date]) -> Bool {
        guard let applicationID = report.applicationID, let started = lastStarts[applicationID] else { return false }
        return started > report.occurredAt
    }

    private func publish(_ change: CrashAssemblerChange, deviceID: DeviceID) {
        let report = change.report
        for observer in observers.values { observer.yield(change) }
        if case .created = change, report.discovery == .live, report.processRole == .application {
            // A crash learned while the action runs is the action's, even when it happened just
            // before the action began (an ANR's report lands seconds after the touch that raised
            // it): only a crash older than its app's latest start is past news.
            let relaunched = Self.relaunched(since: report, lastStarts: watches[deviceID]?.lastStarts ?? [:])
            for (id, waiter) in crashWaiters where waiter.deviceID == deviceID
                && (report.occurredAt >= waiter.after || !relaunched)
                && Self.concerns(report.applicationID, scope: waiter.applicationID)
            {
                crashWaiters[id] = nil
                waiter.continuation.resume(returning: report)
            }
        }
        if report.completeness == .complete || report.pendingReason == .systemReportNotFound {
            for (id, waiter) in settleWaiters where waiter.crashID == report.id {
                settleWaiters[id] = nil
                waiter.continuation.resume()
            }
        }
    }

    /// Every crash as it is created or changes (the device observation stream's `devices.crash`).
    func observe() -> AsyncStream<CrashAssemblerChange> {
        let (stream, continuation) = AsyncStream<CrashAssemblerChange>.makeStream(bufferingPolicy: .unbounded)
        let id = UUID()
        observers[id] = continuation
        continuation.onTermination = { @Sendable _ in
            Task { await self.removeObserver(id) }
        }
        return stream
    }

    private func removeObserver(_ id: UUID) {
        observers[id] = nil
    }

    // MARK: Expected exits

    /// Before Trail ends an app itself. Nil app = every app of the device (selected app unknown,
    /// device-wide operation).
    func beginExpectedExit(deviceID: DeviceID, applicationID: String?) -> ExpectedExitBook.Token? {
        watches[deviceID]?.assembler.beginExpectedExit(applicationID: applicationID, at: clock())
    }

    func settleExpectedExit(deviceID: DeviceID, token: ExpectedExitBook.Token?) {
        guard let token else { return }
        watches[deviceID]?.assembler.settleExpectedExit(token, at: clock())
    }

    /// Runs an operation that ends apps on purpose with its exits marked expected.
    func expectingExit<Value: Sendable>(
        deviceID: DeviceID,
        applicationID: String?,
        operation: @Sendable () async throws -> Value
    ) async throws -> Value {
        let token = beginExpectedExit(deviceID: deviceID, applicationID: applicationID)
        do {
            let value = try await operation()
            settleExpectedExit(deviceID: deviceID, token: token)
            return value
        } catch {
            settleExpectedExit(deviceID: deviceID, token: token)
            throw error
        }
    }

    /// `operation` with every exit of the device expected, when there is a monitor.
    static func expectingDeviceExit<Value: Sendable>(
        _ monitor: DaemonCrashMonitor?,
        deviceID: DeviceID,
        operation: @Sendable () async throws -> Value
    ) async throws -> Value {
        guard let monitor else { return try await operation() }
        return try await monitor.expectingExit(deviceID: deviceID, applicationID: nil, operation: operation)
    }

    // MARK: Actions and waits meet the crash

    /// Whether a crash of `applicationID` concerns an action scoped to `scope` (nil: any user app).
    /// A crash whose app is unknown (no bundle read) may be the scoped app's, so it concerns it.
    static func concerns(_ applicationID: String?, scope: String?) -> Bool {
        guard let scope, let applicationID else { return true }
        return applicationID == scope
    }

    /// Runs an action or wait against the device's crashes: a live crash of its app during it ends
    /// it at once with `application_crashed`; one that happened since the last action (≤ 5 min
    /// ago) and that no action answered with yet fails the next one before it runs.
    ///
    /// The caller supplies the action's app or the client's selection. Nil covers any user app.
    func guardAction<Value: Sendable>(
        deviceID: DeviceID,
        applicationID: String? = nil,
        reopensApplication: Bool = false,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        guard watches[deviceID] != nil else { return try await operation() }
        let scope = applicationID
        // An action that brings the app back (activate) is the answer to its earlier crash, like a
        // launch: the crash is past news, not a reason to refuse.
        if let notice = takeNotice(deviceID: deviceID, scope: scope), !reopensApplication,
           let report = reportOrNil(notice.crashID)
        {
            throw Self.crashedError(report, beforeRequest: true)
        }
        let start = clock()
        return try await withThrowingTaskGroup(of: DaemonCrashRaceOutcome<Value>.self) { group in
            group.addTask {
                do {
                    return .finished(try await DaemonAbandonOnCancel.run(operation))
                } catch {
                    return .failed(error)
                }
            }
            group.addTask { [weak self] in
                guard let self, let report = await self.nextCrash(deviceID: deviceID, applicationID: scope, after: start) else {
                    return .noCrash
                }
                return .crashed(report)
            }
            var failure: (any Error)?
            var finished: Value?
            while let outcome = try await group.next() {
                switch outcome {
                case let .finished(value):
                    // Its app died while it ran, or it lost sight of the app after acting (a signal
                    // crash leaves no log line, so the crash is not known yet): the evidence
                    // decides, within the grace. Without evidence the value is returned as is.
                    if self.died(deviceID: deviceID, scope: scope, since: start)
                        || ((value as? any DaemonCrashGuardedOutcome)?.lostSightOfApplication == true
                            && !self.wasDown(deviceID: deviceID, scope: scope, at: start))
                    {
                        finished = value
                        group.addTask {
                            do {
                                try await self.sleep(.nanoseconds(Int64(Self.deathGraceNanoseconds)))
                            } catch {
                                // Cancelled because the crash arrived (or the request ended):
                                // the outcome is already decided elsewhere.
                                Self.logger.debug("Crash grace after a finished action cancelled", ["device": .public(deviceID)])
                            }
                            return .graceOver
                        }
                        continue
                    }
                    group.cancelAll()
                    return value
                case let .crashed(report):
                    group.cancelAll()
                    await self.delivered(report.id, deviceID: deviceID)
                    throw Self.crashedError(report, beforeRequest: report.occurredAt < start)
                case let .failed(error):
                    failure = error
                    group.addTask {
                        do {
                            try await self.sleep(.nanoseconds(Int64(Self.errorGraceNanoseconds)))
                        } catch is CancellationError {
                            return .graceOver
                        } catch {
                            Self.logger.debug(
                                "Crash error grace fired early: the clock sleep failed",
                                ["device": .public(deviceID), "error.type": .type(of: error)]
                            )
                        }
                        return .graceOver
                    }
                case .graceOver:
                    group.cancelAll()
                    if let finished { return finished }
                    throw failure ?? CancellationError()
                case .noCrash:
                    continue
                }
            }
            throw failure ?? CancellationError()
        }
    }

    /// Whether a process of the action's app ended on the device since `start`. Only a known app
    /// counts: Android reports every process's death, and an action about no app in particular
    /// must not wait on each background process that ends.
    private func died(deviceID: DeviceID, scope: String?, since start: Date) -> Bool {
        guard let scope else { return false }
        return watches[deviceID]?.deaths.contains { death in
            guard death.endedAt >= start else { return false }
            if let applicationID = death.applicationID { return applicationID == scope }
            return death.mayBeAnyUserApp
        } ?? false
    }

    /// Whether the app was already gone when the action began: its last known event is a death
    /// with no start after it. Not seeing the app then is no news, so no crash grace is owed
    /// (a `wait` on an app that is down answers at once).
    private func wasDown(deviceID: DeviceID, scope: String?, at start: Date) -> Bool {
        guard let scope, let watch = watches[deviceID] else { return false }
        guard let death = watch.deaths.filter({ $0.applicationID == scope && $0.endedAt <= start })
            .max(by: { $0.endedAt < $1.endedAt })
        else { return false }
        guard let started = watch.lastStarts[scope] else { return true }
        return started < death.endedAt
    }

    private func takeNotice(deviceID: DeviceID, scope: String?) -> Notice? {
        guard var watch = watches[deviceID] else { return nil }
        let now = clock()
        watch.notices.removeAll { now > $0.noticedAt.addingTimeInterval(Self.noticeLifetime) }
        guard let index = watch.notices.firstIndex(where: { Self.concerns($0.applicationID, scope: scope) }) else {
            watches[deviceID] = watch
            return nil
        }
        let notice = watch.notices.remove(at: index)
        watches[deviceID] = watch
        return notice
    }

    private func delivered(_ crashID: String, deviceID: DeviceID) {
        watches[deviceID]?.notices.removeAll { $0.crashID == crashID }
    }

    private func reportOrNil(_ crashID: String) -> CrashReport? {
        do {
            return try store.report(crashID)
        } catch {
            Self.logger.debug("Crash unreadable", ["crash": .id(crashID), "error": .error(error)])
            return nil
        }
    }

    /// The next live crash of a user app (of `applicationID` when given) on the device at or after
    /// `after`; nil when cancelled or the device stops being watched.
    func nextCrash(deviceID: DeviceID, applicationID: String? = nil, after: Date) async -> CrashReport? {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<CrashReport?, Never>) in
                guard !Task.isCancelled, let watch = watches[deviceID] else {
                    continuation.resume(returning: nil)
                    return
                }
                // A crash that landed between the request starting and this wait registering.
                if let notice = watch.notices.first(where: {
                    $0.noticedAt >= after && Self.concerns($0.applicationID, scope: applicationID)
                }),
                   let report = reportOrNil(notice.crashID)
                {
                    continuation.resume(returning: report)
                    return
                }
                crashWaiters[id] = CrashWaiter(
                    deviceID: deviceID,
                    applicationID: applicationID,
                    after: after,
                    continuation: continuation
                )
            }
        } onCancel: {
            Task { await self.cancelCrashWaiter(id) }
        }
    }

    private func cancelCrashWaiter(_ id: UUID) {
        crashWaiters.removeValue(forKey: id)?.continuation.resume(returning: nil)
    }

    static func crashedError(_ report: CrashReport, beforeRequest: Bool) -> TrailError {
        let summary = CrashReportSummary(report)
        var details: [TrailErrorDetail] = [
            .init(key: "crashId", value: report.id),
            .init(key: "deviceId", value: report.deviceID.rawValue),
            .init(key: "crashKind", value: report.kind.rawValue),
            .init(key: "crashCompleteness", value: report.completeness.rawValue),
            .init(key: "crashOccurredAt", value: report.occurredAt.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))),
            .init(key: "crashOccurredBeforeRequest", value: beforeRequest ? "true" : "false"),
        ]
        if let applicationID = report.applicationID { details.append(.init(key: "applicationId", value: applicationID)) }
        if let pid = report.pid { details.append(.init(key: "processId", value: String(pid))) }
        if let reason = report.pendingReason { details.append(.init(key: "crashPendingReason", value: reason.rawValue)) }
        if let message = report.message {
            details.append(.init(key: "crashMessage", value: CrashReportSummary.prefix(message, bytes: maximumDetailMessageBytes)))
        }
        // A JS fatal's own frame is the JS one; the native thread is React Native reporting it.
        if report.kind == .jsFatal, let frame = report.javascriptFrames?.first(where: { !$0.isInternal }) ?? report.javascriptFrames?.first {
            details.append(.init(key: "crashTopFrame", value: Self.describe(frame)))
        } else if let frame = summary.frames.first(where: \.hasSourceLocation) ?? summary.frames.first {
            details.append(.init(key: "crashTopFrame", value: Self.describe(frame)))
        }
        // An ANR is the system saying the app does not respond: the app did not die.
        let notResponding = report.kind == .anr
        return TrailError(
            code: notResponding ? .applicationNotResponding : .applicationCrashed,
            message: notResponding
                ? "The application is not responding: \(summary.headline)"
                : "The application crashed: \(summary.headline)",
            retryable: false,
            details: details
        )
    }

    /// `symbol (file:line)`, or what the frame has.
    /// `RenderBomb (index.bundle:1:1375906)`; a Release bundle prints no url: `RenderBomb (1:1375906)`.
    static func describe(_ frame: JavaScriptStackFrame) -> String {
        let name = frame.functionName ?? "anonymous"
        let position = [frame.line, frame.column].compactMap { $0.map(String.init) }.joined(separator: ":")
        let location = [frame.url, position.isEmpty ? nil : position].compactMap { $0 }.joined(separator: ":")
        return location.isEmpty ? name : "\(name) (\(location))"
    }

    static func describe(_ frame: CrashFrame) -> String {
        let name = frame.symbol ?? frame.image ?? frame.raw ?? "#\(frame.index)"
        guard let file = frame.file else { return name }
        return frame.line.map { "\(name) (\(file):\($0))" } ?? "\(name) (\(file))"
    }

    // MARK: Reading the collection

    func reports(matching filter: DaemonCrashFilter) -> [CrashReport] {
        store.reports(matching: filter)
    }

    /// One crash by id or unique prefix. `wait`: give a provisional crash up to this long (≤ 30 s)
    /// to become complete; what there is at the deadline comes back, its completeness saying which.
    func report(_ reference: String, wait: Duration? = nil) async throws -> CrashReport {
        let crashID = try store.resolve(reference)
        guard let report = try store.report(crashID) else {
            throw TrailError(code: .invalidArgument, message: "No crash has this id.", details: [.init(key: "crashId", value: reference)])
        }
        guard let wait, report.completeness == .provisional, report.pendingReason == .awaitingSystemReport else {
            return report
        }
        await waitUntilSettled(crashID: crashID, timeout: min(wait, Self.maximumReadWait))
        return try store.report(crashID) ?? report
    }

    private func waitUntilSettled(crashID: String, timeout: Duration) async {
        let id = UUID()
        let timer = Task { [weak self] in
            do {
                try await self?.sleep(timeout)
            } catch is CancellationError {
                return // Settled first: the waiter's own cancel path resumes it.
            } catch {
                // A failed clock sleep acts as if the time elapsed: the waiter must not hang.
                Self.logger.debug(
                    "Settle timeout fired early: the clock sleep failed",
                    ["error.type": .type(of: error)]
                )
            }
            await self?.resumeSettleWaiter(id)
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                guard !Task.isCancelled else {
                    continuation.resume()
                    return
                }
                settleWaiters[id] = SettleWaiter(crashID: crashID, continuation: continuation)
            }
        } onCancel: {
            Task { await self.resumeSettleWaiter(id) }
        }
        timer.cancel()
    }

    private func resumeSettleWaiter(_ id: UUID) {
        settleWaiters.removeValue(forKey: id)?.continuation.resume()
    }

    func folder(_ crashID: String) -> URL {
        store.folder(crashID)
    }

    func export(_ reference: String, to directory: String) throws -> DaemonCrashStore.Export {
        try store.export(try store.resolve(reference), to: directory)
    }

    /// Deletes crashes; one still tracked stops changing, so nothing writes it back.
    /// `references`: full ids or unique prefixes (any case), as the CLI accepts.
    @discardableResult
    func delete(_ references: [String]) throws -> [String] {
        let deleted = try store.delete(references.map { try store.resolve($0) })
        forget(deleted)
        return deleted.map(\.id)
    }

    func delete(matching filter: DaemonCrashFilter) throws -> [String] {
        let deleted = try store.delete(matching: filter)
        forget(deleted)
        return deleted.map(\.id)
    }

    private func forget(_ deleted: [CrashReport]) {
        for (deviceID, reports) in Dictionary(grouping: deleted, by: \.deviceID) {
            let ids = Set(reports.map(\.id))
            watches[deviceID]?.assembler.forget(crashIDs: ids)
            watches[deviceID]?.notices.removeAll { ids.contains($0.crashID) }
        }
    }
}
