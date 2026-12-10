import Foundation
import Synchronization
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools

@testable import TrailDaemon

/// A platform whose evidence the test sends by hand.
final class FakeCrashEvidenceProvider: CrashEvidenceProvider, @unchecked Sendable {
    let namespace: DeviceNamespace = .iOSSimulator
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<CrashEvidence, any Error>.Continuation?
    private var watchWaiters: [CheckedContinuation<Void, Never>] = []
    private var sent = 0
    private let historyReports: [CrashSystemReport]

    init(history: [CrashSystemReport] = []) {
        historyReports = history
    }

    func watch(_ target: CrashWatchTarget) async throws -> CrashEvidenceSubscription {
        let (events, continuation) = AsyncThrowingStream<CrashEvidence, any Error>.makeStream()
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            self.continuation = continuation
            defer { watchWaiters = [] }
            return watchWaiters
        }
        for waiter in waiting { waiter.resume() }
        return CrashEvidenceSubscription(events: events, close: { continuation.finish() })
    }

    /// Returns once the monitor has opened its watch (the stream `send` feeds).
    func waitUntilWatching() async {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let ready = lock.withLock { () -> Bool in
                if continuation != nil { return true }
                watchWaiters.append(waiter)
                return false
            }
            if ready { waiter.resume() }
        }
    }

    /// What the monitor ingests once it has taken in everything sent and the history: the
    /// argument of `DaemonCrashMonitor.waitUntilIngested(atLeast:)`.
    var evidenceHandedOver: Int { lock.withLock { sent } + historyReports.count }

    func history(_ target: CrashWatchTarget) async throws -> [CrashSystemReport] {
        historyReports
    }

    var isWatching: Bool { lock.withLock { continuation != nil } }

    func send(_ evidence: CrashEvidence) {
        let open = lock.withLock { () -> AsyncThrowingStream<CrashEvidence, any Error>.Continuation? in
            if continuation != nil { sent += 1 }
            return continuation
        }
        _ = open?.yield(evidence)
    }
}

@Suite("Crash monitor", .timeLimit(.minutes(1)))
struct DaemonCrashMonitorTests {
    static let device = try! DeviceID(namespace: .iOSSimulator, nativeIdentifier: "D5412577-3A1C-4C1A-9BD7-FCFBE3BA26FB")
    static let app = "com.trail.sample.nativeios"

    static func temporaryStore() throws -> DaemonCrashStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-crash-monitor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return DaemonCrashStore(directory: url)
    }

    static func exit(pid: Int32 = 42) -> CrashEvidence {
        let now = Date()
        return .processExited(CrashProcessExit(
            pid: pid,
            applicationID: app,
            processName: "Trail Native Sample iOS",
            at: now,
            source: CrashSource(kind: .processExit, reference: "pid \(pid)", capturedAt: now)
        ))
    }

    /// The process's own crash log: the evidence that makes its exit a crash.
    static func signal(pid: Int32 = 42, app: String = DaemonCrashMonitorTests.app) -> CrashEvidence {
        let now = Date()
        return .logSignal(CrashLogSignal(
            pid: pid,
            applicationID: app,
            processName: "Trail Native Sample iOS",
            at: now,
            kind: .swiftFatal,
            message: "CrashFixtureView.swift:76: Fatal error: TRAIL-CRASH-V1:swift-fatal",
            source: CrashSource(kind: .processLog, excerpt: "raw", capturedAt: now)
        ))
    }

    static func exit(pid: Int32, app: String) -> CrashEvidence {
        let now = Date()
        return .processExited(CrashProcessExit(
            pid: pid,
            applicationID: app,
            processName: app,
            at: now,
            source: CrashSource(kind: .processExit, reference: "pid \(pid)", capturedAt: now)
        ))
    }

    static func report(id: String, pid: Int32 = 42, at date: Date) -> CrashSystemReport {
        CrashSystemReport(
            systemReportID: id,
            pid: pid,
            processName: "Trail Native Sample iOS",
            applicationID: app,
            processRole: .application,
            occurredAt: date,
            kind: .signal,
            exception: CrashException(type: "EXC_BREAKPOINT", signal: "SIGTRAP"),
            source: CrashSource(kind: .systemReport, reference: "/tmp/\(id).ips", capturedAt: date),
            attachment: .contents(name: "\(id).ips", data: Data("raw".utf8))
        )
    }

    /// Returns once the monitor has taken in everything the provider sent (and the history): its
    /// state, the collection on disk and its waiters, are then what that evidence made them.
    static func settle(_ monitor: DaemonCrashMonitor, _ provider: FakeCrashEvidenceProvider) async {
        await monitor.waitUntilIngested(atLeast: provider.evidenceHandedOver)
    }

    /// A monitor over one watched device. Its graces run on `graceClock`: a fake one that never
    /// advances unless the test does, so a grace that should not start leaves no pending sleep.
    static func started(
        history: [CrashSystemReport] = [],
        graceClock: any RuntimeClock = FakeRuntimeClock()
    ) async throws -> (DaemonCrashMonitor, FakeCrashEvidenceProvider, DaemonCrashStore) {
        let store = try temporaryStore()
        let provider = FakeCrashEvidenceProvider(history: history)
        let monitor = DaemonCrashMonitor(
            store: store,
            providers: [provider],
            applications: { _ in [] },
            graceClock: graceClock
        )
        await monitor.watch(device)
        await provider.waitUntilWatching()
        return (monitor, provider, store)
    }

    @Test("Crash capture watches exactly the devices it is given: a device this Trail does not own is never read")
    func watchesOnlyGivenDevices() async throws {
        let store = try Self.temporaryStore()
        let provider = FakeCrashEvidenceProvider(history: [])
        let reads = Counter()
        let monitor = DaemonCrashMonitor(store: store, providers: [provider], applications: { _ in
            reads.increment()
            return []
        })

        await monitor.watch(only: [])
        #expect(!provider.isWatching)

        // The monitor handles these in order: a read or a watch for the empty set would show as a
        // second read, or an earlier opening, by the time the given device is watched.
        await monitor.watch(only: [Self.device])
        await provider.waitUntilWatching()
        await reads.waitFor(1)
        #expect(reads.value == 1)
        await monitor.shutdown()
    }

    @Test("An app's version is read once per opening of the app, not on every process start")
    func versionOncePerOpening() async throws {
        let store = try Self.temporaryStore()
        let provider = FakeCrashEvidenceProvider(history: [])
        let reads = Counter()
        let now = LockedDate(Date())
        let monitor = DaemonCrashMonitor(
            store: store,
            providers: [provider],
            applications: { _ in
                reads.increment()
                return []
            },
            clock: { now.value }
        )
        await monitor.watch(only: [Self.device])
        await provider.waitUntilWatching()
        await reads.waitFor(1)

        let start = { (pid: Int32) in
            provider.send(.processStarted(CrashProcessStart(pid: pid, applicationID: Self.app, processName: Self.app, at: Date())))
        }
        start(50)
        await reads.waitFor(2)
        // Another process of the same running app: nothing to read. The monitor has taken the
        // start in (and decided) before the app ends and opens again, which does read: a read for
        // the second process would be a fourth by the time the third lands.
        now.advance(by: 30)
        start(51)
        await Self.settle(monitor, provider)
        provider.send(Self.exit(pid: 51, app: Self.app))
        now.advance(by: 30)
        start(52)
        await reads.waitFor(3)
        await Self.settle(monitor, provider)
        #expect(reads.value == 3)
        await monitor.shutdown()
    }

    @Test("A provisional crash says its report was not found at its own deadline, without a periodic tick")
    func deadlineWakesTheTimer() async throws {
        let store = try Self.temporaryStore()
        let provider = FakeCrashEvidenceProvider(history: [])
        let monitor = DaemonCrashMonitor(
            store: store,
            providers: [provider],
            applications: { _ in [] },
            configuration: .init(reportDeadline: 0.3)
        )
        await monitor.watch(Self.device)
        await provider.waitUntilWatching()
        let changes = await monitor.observe()
        // The timer slept for the housekeeping interval; the exit brings a nearer deadline.
        provider.send(Self.signal())
        provider.send(Self.exit())
        await Self.settle(monitor, provider)
        #expect(store.reports().count == 1)
        #expect(store.reports().first?.pendingReason == .awaitingSystemReport)
        // Only the deadline's own wake-up changes it again (no report ever arrives).
        for await change in changes where change.report.pendingReason == .systemReportNotFound { break }
        #expect(store.reports().first?.pendingReason == .systemReportNotFound)
        let sleep = await monitor.timerSleep(deviceID: Self.device)
        #expect(sleep == DaemonCrashMonitor.housekeepingInterval)
        await monitor.shutdown()
    }

    @Test("A live crash is born with the installed app's version, before any system report")
    func versionFromInstalledApplication() async throws {
        let store = try Self.temporaryStore()
        let provider = FakeCrashEvidenceProvider(history: [])
        let installed = try InstalledApplication(applicationID: Self.app, name: "Sample", isSystem: false, version: "2.3", build: "41")
        let monitor = DaemonCrashMonitor(store: store, providers: [provider], applications: { _ in [installed] })
        await monitor.watch(Self.device)
        await provider.waitUntilWatching()
        provider.send(Self.signal())
        provider.send(Self.exit())
        // Written once, already with the version: never seen without it.
        await Self.settle(monitor, provider)
        let crash = try #require(store.reports().first)
        #expect(crash.application == CrashApplicationInfo(version: "2.3", build: "41"))
        #expect(crash.completeness == .provisional)
        await monitor.shutdown()
    }

    @Test("History comes in as history; a live death then its report become one complete crash with the raw source kept")
    func liveAndHistory() async throws {
        let old = Self.report(id: "OLD", pid: 7, at: Date(timeIntervalSinceNow: -3_600))
        let (monitor, provider, store) = try await Self.started(history: [old])
        await Self.settle(monitor, provider)
        #expect(store.reports().count == 1)
        #expect(store.reports().first?.discovery == .history)

        provider.send(Self.signal())
        provider.send(Self.exit())
        await Self.settle(monitor, provider)
        #expect(store.reports().count == 2)
        provider.send(.systemReport(Self.report(id: "NEW", at: Date()), discovery: .live))
        await Self.settle(monitor, provider)
        #expect(store.reports().first?.completeness == .complete)
        let crash = try #require(store.reports().first)
        #expect(crash.discovery == .live)
        #expect(crash.systemReportID == "NEW")
        let kept = try #require(crash.sources.last?.file)
        #expect(FileManager.default.fileExists(atPath: store.folder(crash.id).appendingPathComponent(kept).path))
        await monitor.shutdown()
    }

    @Test("History older than the retention stays out; a recent one comes in")
    func historyRetention() async throws {
        let expired = Self.report(id: "EXPIRED", pid: 5, at: Date(timeIntervalSinceNow: -DaemonCrashStore.retention - 60))
        let recent = Self.report(id: "RECENT", pid: 6, at: Date(timeIntervalSinceNow: -60))
        let (monitor, provider, store) = try await Self.started(history: [expired, recent])
        await Self.settle(monitor, provider)
        #expect(store.reports().count == 1)
        #expect(store.reports().map(\.systemReportID) == ["RECENT"])
        await monitor.shutdown()
    }

    @Test("An action running when the app dies ends at once with application_crashed")
    func actionMeetsCrash() async throws {
        let (monitor, provider, _) = try await Self.started()
        let running = OneShot()
        async let outcome: Void = monitor.guardAction(deviceID: Self.device) {
            running.fire()
            // Until the crash cancels it (the one sleep the test never waits out).
            try await Task.sleep(for: .seconds(20))
        }
        await running.wait()
        provider.send(Self.signal())
        provider.send(Self.exit())
        do {
            try await outcome
            Issue.record("the action should have ended with the crash")
        } catch let error as TrailError {
            #expect(error.code == .applicationCrashed)
            #expect(error.details.contains { $0.key == "crashId" })
            #expect(error.details.contains(.init(key: "crashOccurredBeforeRequest", value: "false")))
            #expect(error.details.contains(.init(key: "crashCompleteness", value: "provisional")))
        }
        await monitor.shutdown()
    }

    @Test("The crash answers at once even when the action does not stop on cancellation")
    func crashDoesNotWaitForUncancellableAction() async throws {
        let (monitor, provider, _) = try await Self.started()
        let started = ContinuousClock.now
        let running = OneShot()
        let release = OneShot()
        // Ends the action when the test is done, or after 6 s if the crash never answered.
        let releaser = Task {
            try? await Task.sleep(for: .seconds(6))
            release.fire()
        }
        async let outcome: Void = monitor.guardAction(deviceID: Self.device) {
            running.fire()
            // Deaf to cancellation (as an Android settle is), without holding a thread.
            await release.wait()
        }
        await running.wait()
        provider.send(Self.signal())
        provider.send(Self.exit())
        do {
            try await outcome
            Issue.record("the action should have ended with the crash")
        } catch let error as TrailError {
            #expect(error.code == .applicationCrashed)
        }
        #expect(ContinuousClock.now - started < .seconds(3))
        releaser.cancel()
        release.fire()
        await monitor.shutdown()
    }

    static func ended(pid: Int32 = 42, app: String? = DaemonCrashMonitorTests.app, at now: Date = Date()) -> CrashEvidence {
        return .processEnded(CrashProcessExit(
            pid: pid,
            applicationID: app,
            processName: app ?? "?",
            at: now,
            source: CrashSource(kind: .processExit, reference: "pid \(pid)", capturedAt: now)
        ))
    }

    @Test("The confirmed copy of an end that came before the action does not hold it back")
    func confirmedEndBeforeActionDoesNotWait() async throws {
        let grace = FakeRuntimeClock()
        let (monitor, provider, _) = try await Self.started(graceClock: grace)
        await monitor.noteSelectedApplication(deviceID: Self.device, applicationID: Self.app)
        let endedAt = Date()
        provider.send(Self.ended(at: endedAt))
        await Self.settle(monitor, provider)
        try await monitor.guardAction(deviceID: Self.device) {
            // The iOS watcher confirms the same end 0.3 s later.
            provider.send(.processExited(CrashProcessExit(
                pid: 42,
                applicationID: Self.app,
                processName: Self.app,
                at: endedAt,
                source: CrashSource(kind: .processExit, reference: "pid 42", capturedAt: endedAt)
            )))
            await Self.settle(monitor, provider)
        }
        // It returned with the grace clock never advanced: no grace was owed.
        #expect(grace.pendingSleeps == 0)
        await monitor.shutdown()
    }

    @Test("An iOS end with no app read still holds the action for its evidence")
    func unknownAppEndWaits() async throws {
        let grace = FakeRuntimeClock()
        let (monitor, provider, _) = try await Self.started(graceClock: grace)
        await monitor.noteSelectedApplication(deviceID: Self.device, applicationID: Self.app)
        let outcome = Task {
            try await monitor.guardAction(deviceID: Self.device) {
                provider.send(Self.ended(app: nil))
                await Self.settle(monitor, provider)
            }
        }
        // The action is done and the grace for the evidence has begun: it holds the answer for
        // exactly the death grace.
        await grace.waitForPendingSleeps(1)
        grace.advance(by: DaemonCrashMonitor.deathGraceNanoseconds - 1)
        #expect(grace.pendingSleeps == 1)
        grace.advance(by: 1)
        try await outcome.value
        await monitor.shutdown()
    }

    @Test("An action that finished while its app died answers with the crash once the evidence lands")
    func finishedActionWaitsForDeathEvidence() async throws {
        let grace = FakeRuntimeClock()
        let (monitor, provider, _) = try await Self.started(graceClock: grace)
        await monitor.noteSelectedApplication(deviceID: Self.device, applicationID: Self.app)
        async let outcome: Void = monitor.guardAction(deviceID: Self.device) {
            provider.send(Self.ended())
            await Self.settle(monitor, provider)
        }
        // The action finished; its answer waits on the grace for the evidence.
        await grace.waitForPendingSleeps(1)
        provider.send(Self.exit())
        provider.send(.systemReport(Self.report(id: "SIGSEGV", at: Date()), discovery: .live))
        do {
            try await outcome
            Issue.record("the action should have answered with the crash")
        } catch let error as TrailError {
            #expect(error.code == .applicationCrashed)
            #expect(error.details.contains(.init(key: "crashOccurredBeforeRequest", value: "false")))
        }
        await monitor.shutdown()
    }

    @Test("An action whose app ended without crash evidence returns its value after the grace")
    func finishedActionDeathWithoutCrash() async throws {
        let grace = FakeRuntimeClock()
        let (monitor, provider, store) = try await Self.started(graceClock: grace)
        await monitor.noteSelectedApplication(deviceID: Self.device, applicationID: Self.app)
        let outcome = Task {
            try await monitor.guardAction(deviceID: Self.device) {
                provider.send(Self.ended())
                await Self.settle(monitor, provider)
                return 7
            }
        }
        await grace.waitForPendingSleeps(1)
        grace.advance(by: DaemonCrashMonitor.deathGraceNanoseconds - 1)
        #expect(grace.pendingSleeps == 1)
        grace.advance(by: 1)
        #expect(try await outcome.value == 7)
        #expect(store.reports().isEmpty)
        await monitor.shutdown()
    }

    struct LostSight: DaemonCrashGuardedOutcome, Sendable {
        let lostSightOfApplication: Bool
    }

    @Test("An action that lost sight of its app answers with the crash that lands after it finished")
    func lostSightWaitsForCrash() async throws {
        let grace = FakeRuntimeClock()
        let (monitor, provider, _) = try await Self.started(graceClock: grace)
        async let outcome: LostSight = monitor.guardAction(deviceID: Self.device) {
            LostSight(lostSightOfApplication: true)
        }
        // The process ends only after the report is written (iOS signal crash): after the action
        // finished, while its answer waits on the grace.
        await grace.waitForPendingSleeps(1)
        provider.send(Self.exit())
        provider.send(.systemReport(Self.report(id: "SEGV", at: Date()), discovery: .live))
        do {
            _ = try await outcome
            Issue.record("the action should have answered with the crash")
        } catch let error as TrailError {
            #expect(error.code == .applicationCrashed)
        }
        await monitor.shutdown()
    }

    @Test("An action that kept sight of its app returns at once")
    func keptSightDoesNotWait() async throws {
        let grace = FakeRuntimeClock()
        let (monitor, _, _) = try await Self.started(graceClock: grace)
        let value = try await monitor.guardAction(deviceID: Self.device) { LostSight(lostSightOfApplication: false) }
        #expect(!value.lostSightOfApplication)
        #expect(grace.pendingSleeps == 0)
        await monitor.shutdown()
    }

    @Test("Another app's process ending does not hold an action back")
    func otherAppDeathDoesNotWait() async throws {
        let grace = FakeRuntimeClock()
        let (monitor, provider, _) = try await Self.started(graceClock: grace)
        await monitor.noteSelectedApplication(deviceID: Self.device, applicationID: Self.app)
        try await monitor.guardAction(deviceID: Self.device) {
            provider.send(Self.ended(pid: 77, app: "com.other"))
            await Self.settle(monitor, provider)
        }
        #expect(grace.pendingSleeps == 0)
        await monitor.shutdown()
    }

    @Test("An ANR the system declares during an action answers application_not_responding with its crash id")
    func anrAnswersNotResponding() async throws {
        let (monitor, provider, _) = try await Self.started()
        let running = OneShot()
        async let outcome: Void = monitor.guardAction(deviceID: Self.device, applicationID: Self.app) {
            running.fire()
            try await Task.sleep(for: .seconds(20))
        }
        await running.wait()
        let anr = CrashSystemReport(
            systemReportID: "ANR",
            pid: 42,
            processName: Self.app,
            applicationID: Self.app,
            processRole: .application,
            occurredAt: Date(),
            kind: .anr,
            message: "Input dispatching timed out",
            source: CrashSource(kind: .dropbox, reference: "ANR", capturedAt: Date())
        )
        provider.send(.systemReport(anr, discovery: .live))
        do {
            try await outcome
            Issue.record("the action should have ended with the ANR")
        } catch let error as TrailError {
            #expect(error.code == .applicationNotResponding)
            #expect(error.details.contains { $0.key == "crashId" })
            #expect(error.details.contains(.init(key: "crashKind", value: "anr")))
        }
        await monitor.shutdown()
    }

    @Test("An ANR raised just before the action and learned while it runs is the action's; after a relaunch it is not")
    func anrLearnedDuringAction() async throws {
        func anr(_ id: String, at occurredAt: Date) -> CrashEvidence {
            .systemReport(CrashSystemReport(
                systemReportID: id,
                pid: 42,
                processName: Self.app,
                applicationID: Self.app,
                processRole: .application,
                occurredAt: occurredAt,
                kind: .anr,
                message: "Input dispatching timed out",
                source: CrashSource(kind: .dropbox, reference: id, capturedAt: Date())
            ), discovery: .live)
        }
        let (monitor, provider, _) = try await Self.started()
        let running = OneShot()
        async let outcome: Void = monitor.guardAction(deviceID: Self.device, applicationID: Self.app) {
            running.fire()
            try await Task.sleep(for: .seconds(20))
        }
        await running.wait()
        provider.send(anr("ANR-EARLY", at: Date().addingTimeInterval(-2)))
        do {
            try await outcome
            Issue.record("the action should have ended with the ANR learned while it ran")
        } catch let error as TrailError {
            #expect(error.code == .applicationNotResponding)
            #expect(error.details.contains(.init(key: "crashOccurredBeforeRequest", value: "true")))
        }

        provider.send(.processStarted(CrashProcessStart(pid: 43, applicationID: Self.app, processName: Self.app, at: Date().addingTimeInterval(-1))))
        await Self.settle(monitor, provider)
        let relaunchedRunning = OneShot()
        let release = OneShot()
        let relaunched = Task {
            try await monitor.guardAction(deviceID: Self.device, applicationID: Self.app) {
                relaunchedRunning.fire()
                await release.wait()
            }
        }
        await relaunchedRunning.wait()
        provider.send(anr("ANR-OLD", at: Date().addingTimeInterval(-2)))
        await Self.settle(monitor, provider)
        release.fire()
        try await relaunched.value
        // Nor is it left for the next action.
        try await monitor.guardAction(deviceID: Self.device, applicationID: Self.app) { () }
        await monitor.shutdown()
    }

    @Test("A crash between commands fails the next action once, before it runs; the one after runs")
    func crashBetweenCommands() async throws {
        let (monitor, provider, store) = try await Self.started()
        provider.send(Self.signal())
        provider.send(Self.exit())
        await Self.settle(monitor, provider)
        #expect(!store.reports().isEmpty)
        let ran = LockedFlag()
        do {
            try await monitor.guardAction(deviceID: Self.device) { ran.set() }
            Issue.record("the next action should answer with the crash")
        } catch let error as TrailError {
            #expect(error.code == .applicationCrashed)
            #expect(error.details.contains(.init(key: "crashOccurredBeforeRequest", value: "true")))
        }
        #expect(!ran.value)
        try await monitor.guardAction(deviceID: Self.device) { ran.set() }
        #expect(ran.value)
        await monitor.shutdown()
    }

    @Test("A relaunched app is no longer answered with its old crash")
    func relaunchClearsNotice() async throws {
        let (monitor, provider, store) = try await Self.started()
        provider.send(Self.signal())
        provider.send(Self.exit())
        provider.send(.processStarted(CrashProcessStart(pid: 50, applicationID: Self.app, processName: "Trail Native Sample iOS", at: Date())))
        await Self.settle(monitor, provider)
        #expect(!store.reports().isEmpty)
        try await monitor.guardAction(deviceID: Self.device) { () }
        await monitor.shutdown()
    }

    @Test("An exit Trail asked for is not a crash")
    func expectedExit() async throws {
        let (monitor, provider, store) = try await Self.started()
        try await monitor.expectingExit(deviceID: Self.device, applicationID: Self.app) {
            provider.send(Self.signal())
            provider.send(Self.exit())
            await Self.settle(monitor, provider)
        }
        #expect(store.reports().isEmpty)
        await monitor.shutdown()
    }

    @Test("Reading a provisional crash can wait for its report")
    func readWaits() async throws {
        let grace = FakeRuntimeClock()
        let (monitor, provider, store) = try await Self.started(graceClock: grace)
        provider.send(Self.signal())
        provider.send(Self.exit())
        await Self.settle(monitor, provider)
        let id = try #require(store.reports().first?.id)
        let reading = Task { try await monitor.report(String(id.prefix(20)).lowercased(), wait: .seconds(5)) }
        // The read is waiting (its timer is the pending sleep, never advanced); the report lands.
        await grace.waitForPendingSleeps(1)
        provider.send(.systemReport(Self.report(id: "LATE", at: Date()), discovery: .live))
        let read = try await reading.value
        #expect(read.completeness == .complete)
        let unchanged = try await monitor.report(id, wait: nil)
        #expect(unchanged.id == id)
        await monitor.shutdown()
    }

    @Test("A JS fatal's top frame is its JS frame, not React Native's reporting thread")
    func jsFatalTopFrame() {
        var report = CrashReport(
            id: "JS", deviceID: Self.device, applicationID: Self.app, processName: Self.app, pid: 1,
            processRole: .application, discovery: .live, kind: .jsFatal, completeness: .complete,
            occurredAt: Date()
        )
        report.crashedThread = CrashThread(name: "mqt_native_modules", frames: [
            CrashFrame(index: 0, symbol: "com.facebook.react.modules.core.ExceptionsManagerModule.reportException", file: "ExceptionsManagerModule.kt", line: 52),
        ])
        report.javascriptFrames = [JavaScriptStackFrame(functionName: "RenderBomb", url: nil, line: 1, column: 1375906)]
        let error = DaemonCrashMonitor.crashedError(report, beforeRequest: false)
        #expect(error.details.contains(.init(key: "crashTopFrame", value: "RenderBomb (1:1375906)")))
    }

    @Test("The error names the crash, its headline and top frame")
    func errorShape() {
        let report = CrashReport(
            id: "01J00000000000000000000000",
            deviceID: Self.device,
            applicationID: Self.app,
            processName: "Trail Native Sample iOS",
            pid: 42,
            processRole: .application,
            discovery: .live,
            kind: .swiftFatal,
            completeness: .provisional,
            pendingReason: .awaitingSystemReport,
            occurredAt: Date(timeIntervalSince1970: 1_800_000_000),
            message: "CrashFixtureView.swift:76: Fatal error: TRAIL-CRASH-V1:swift-fatal",
            crashedThread: CrashThread(index: 0, frames: [
                CrashFrame(index: 0, symbol: "_assertionFailure"),
                CrashFrame(index: 1, symbol: "static CrashTrigger.fire(_:)", file: "CrashFixtureView.swift", line: 76),
            ])
        )
        let error = DaemonCrashMonitor.crashedError(report, beforeRequest: false)
        #expect(error.code == .applicationCrashed)
        #expect(error.message == "The application crashed: CrashFixtureView.swift:76: Fatal error: TRAIL-CRASH-V1:swift-fatal")
        #expect(error.details.contains(.init(key: "crashTopFrame", value: "static CrashTrigger.fire(_:) (CrashFixtureView.swift:76)")))
        #expect(error.details.contains(.init(key: "crashPendingReason", value: "awaiting_system_report")))
        #expect(error.details.contains(.init(key: "processId", value: "42")))
    }

    @Test("Observers get the crash with its system report's kept copy, as written")
    func observersGetKeptCopy() async throws {
        let (monitor, provider, _) = try await Self.started()
        let updates = await monitor.observe()
        provider.send(Self.signal())
        provider.send(Self.exit())
        provider.send(.systemReport(Self.report(id: "KEPT", at: Date()), discovery: .live))
        var complete: CrashReport?
        for await change in updates where change.report.completeness == .complete {
            complete = change.report
            break
        }
        let source = try #require(complete?.sources.first { $0.systemReportID == "KEPT" })
        #expect(source.file != nil)
        await monitor.shutdown()
    }

    @Test("A deleted crash is not written back by its deadline nor by its late report")
    func deletedCrashStaysDeleted() async throws {
        let store = try Self.temporaryStore()
        let provider = FakeCrashEvidenceProvider()
        let now = LockedDate(Date())
        let monitor = DaemonCrashMonitor(
            store: store,
            providers: [provider],
            applications: { _ in [] },
            configuration: .init(reportDeadline: 0.2),
            clock: { now.value }
        )
        await monitor.watch(Self.device)
        await provider.waitUntilWatching()
        provider.send(Self.signal())
        provider.send(Self.exit())
        await Self.settle(monitor, provider)
        #expect(store.reports().count == 1)
        let id = try #require(store.reports().first?.id)
        try await monitor.delete([id])
        provider.send(.systemReport(Self.report(id: "LATE", at: Date()), discovery: .live))
        await Self.settle(monitor, provider)
        // Past the report deadline, ticked by hand on the host clock the monitor reads.
        now.advance(by: 5)
        await monitor.tick(deviceID: Self.device)
        #expect(store.reports().isEmpty)
        #expect(store.knownSystemReportIDs(deviceID: Self.device).contains("LATE"))
        await monitor.shutdown()
    }

    @Test("An exit with no crash evidence is never a crash and never fails an action")
    func bareExitIsNotACrash() async throws {
        let store = try Self.temporaryStore()
        let provider = FakeCrashEvidenceProvider()
        let now = LockedDate(Date())
        let monitor = DaemonCrashMonitor(
            store: store,
            providers: [provider],
            applications: { _ in [] },
            configuration: .init(reportDeadline: 0.2),
            clock: { now.value }
        )
        await monitor.watch(Self.device)
        await provider.waitUntilWatching()
        provider.send(Self.exit())
        await Self.settle(monitor, provider)
        // Past the report deadline, ticked by hand on the host clock the monitor reads.
        now.advance(by: 5)
        await monitor.tick(deviceID: Self.device)
        #expect(store.reports().isEmpty)
        let ran = LockedFlag()
        try await monitor.guardAction(deviceID: Self.device) { ran.set() }
        #expect(ran.value)
        await monitor.shutdown()
    }

    @Test("A crash of another app does not fail an action about the selected app")
    func noticeIsScopedToTheApp() async throws {
        let (monitor, provider, store) = try await Self.started()
        await monitor.noteSelectedApplication(deviceID: Self.device, applicationID: Self.app)
        provider.send(Self.signal(pid: 77, app: "com.other"))
        provider.send(Self.exit(pid: 77, app: "com.other"))
        await Self.settle(monitor, provider)
        #expect(!store.reports().isEmpty)
        let ran = LockedFlag()
        try await monitor.guardAction(deviceID: Self.device) { ran.set() }
        #expect(ran.value)
        // An action that names the other app meets its crash.
        await #expect(throws: TrailError.self) {
            try await monitor.guardAction(deviceID: Self.device, applicationID: "com.other") {}
        }
        await monitor.shutdown()
    }

    @Test("A crash nobody heard about stops failing actions after 5 minutes")
    func noticeExpires() async throws {
        let store = try Self.temporaryStore()
        let provider = FakeCrashEvidenceProvider()
        let offset = LockedOffset()
        let monitor = DaemonCrashMonitor(
            store: store,
            providers: [provider],
            applications: { _ in [] },
            clock: { Date().addingTimeInterval(offset.value) }
        )
        await monitor.watch(Self.device)
        await provider.waitUntilWatching()
        provider.send(Self.signal())
        provider.send(Self.exit())
        await Self.settle(monitor, provider)
        #expect(!store.reports().isEmpty)
        offset.set(DaemonCrashMonitor.noticeLifetime + 1)
        let ran = LockedFlag()
        try await monitor.guardAction(deviceID: Self.device) { ran.set() }
        #expect(ran.value)
        await monitor.shutdown()
    }

    @Test("A preinstalled app's crash is the system's: listed as such and never what an action meets")
    func systemApplicationCrash() async throws {
        let store = try Self.temporaryStore()
        let provider = FakeCrashEvidenceProvider(history: [])
        let gms = "com.google.android.gms"
        let installed = try InstalledApplication(applicationID: gms, name: "Google Play services", isSystem: true)
        let monitor = DaemonCrashMonitor(store: store, providers: [provider], applications: { _ in [installed] })
        await monitor.watch(Self.device)
        await provider.waitUntilWatching()
        let now = Date()
        provider.send(.logSignal(CrashLogSignal(
            pid: 90, applicationID: gms, processName: gms, at: now, kind: .javaException,
            message: "java.lang.IllegalStateException", source: CrashSource(kind: .processLog, excerpt: "raw", capturedAt: now)
        )))
        provider.send(Self.exit(pid: 90, app: gms))
        var all = DaemonCrashFilter()
        all.includeSystem = true
        await Self.settle(monitor, provider)
        #expect(!store.reports(matching: all).isEmpty)
        #expect(store.reports(matching: all).first?.processRole == .system)
        // Out of the default list, like any system crash.
        #expect(store.reports().isEmpty)
        let ran = LockedFlag()
        try await monitor.guardAction(deviceID: Self.device) { ran.set() }
        #expect(ran.value)
        await monitor.shutdown()
    }

    @Test("Losing sight of an app that was already down answers at once")
    func lostSightOfDownAppDoesNotWait() async throws {
        let grace = FakeRuntimeClock()
        let (monitor, provider, _) = try await Self.started(graceClock: grace)
        provider.send(Self.ended(pid: 42, app: Self.app, at: Date().addingTimeInterval(-1)))
        await Self.settle(monitor, provider)
        let value = try await monitor.guardAction(deviceID: Self.device, applicationID: Self.app) {
            LostSight(lostSightOfApplication: true)
        }
        #expect(value.lostSightOfApplication)
        #expect(grace.pendingSleeps == 0)
        await monitor.shutdown()
    }

    @Test("Bringing a crashed app back is not refused with its crash, which is then past news")
    func reopenAfterCrash() async throws {
        let (monitor, provider, store) = try await Self.started()
        provider.send(Self.signal())
        provider.send(Self.exit())
        await Self.settle(monitor, provider)
        #expect(!store.reports().isEmpty)
        let ran = LockedFlag()
        try await monitor.guardAction(deviceID: Self.device, applicationID: Self.app, reopensApplication: true) { ran.set() }
        #expect(ran.value)
        try await monitor.guardAction(deviceID: Self.device, applicationID: Self.app) { () }
        await monitor.shutdown()
    }

    @Test("The report of an exit Trail asked for never comes back from history")
    func expectedExitReportForgotten() async throws {
        let (monitor, provider, store) = try await Self.started()
        try await monitor.expectingExit(deviceID: Self.device, applicationID: Self.app) {
            provider.send(Self.exit())
            await Self.settle(monitor, provider)
        }
        provider.send(.systemReport(Self.report(id: "ASKED", at: Date()), discovery: .live))
        await Self.settle(monitor, provider)
        #expect(store.forgottenSystemReportIDs(deviceID: Self.device).contains("ASKED"))
        #expect(store.reports().isEmpty)
        await monitor.shutdown()
    }
}

final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func set() { lock.withLock { flag = true } }
    var value: Bool { lock.withLock { flag } }
}

final class LockedOffset: @unchecked Sendable {
    private let lock = NSLock()
    private var offset: TimeInterval = 0

    func set(_ value: TimeInterval) { lock.withLock { offset = value } }
    var value: TimeInterval { lock.withLock { offset } }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var waiters: [(atLeast: Int, continuation: CheckedContinuation<Void, Never>)] = []

    var value: Int { lock.withLock { count } }

    func increment() {
        let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            count += 1
            let ready = waiters.filter { $0.atLeast <= count }.map(\.continuation)
            waiters.removeAll { $0.atLeast <= count }
            return ready
        }
        for waiter in ready { waiter.resume() }
    }

    /// Returns once the count has reached `target`.
    func waitFor(_ target: Int) async {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let reached = lock.withLock { () -> Bool in
                if count >= target { return true }
                waiters.append((target, waiter))
                return false
            }
            if reached { waiter.resume() }
        }
    }
}

/// A signal fired once: everyone who waits, before or after, is let through.
final class OneShot: Sendable {
    private struct State {
        var fired = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    func fire() {
        let waiting = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.fired = true
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiting { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let fired = state.withLock { state -> Bool in
                if state.fired { return true }
                state.waiters.append(waiter)
                return false
            }
            if fired { waiter.resume() }
        }
    }
}

private final class LockedDate: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date

    init(_ date: Date) {
        self.date = date
    }

    var value: Date { lock.withLock { date } }

    func advance(by seconds: TimeInterval) {
        lock.withLock { date = date.addingTimeInterval(seconds) }
    }
}
