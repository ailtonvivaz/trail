import Foundation
import Testing
import TrailRuntime
@testable import TrailTools

@Suite("Crash assembler", .timeLimit(.minutes(1)))
struct CrashAssemblerTests {
    static let device = try! DeviceID(namespace: .iOSSimulator, nativeIdentifier: "D5412577-3A1C-4C1A-9BD7-FCFBE3BA26FB")
    static let app = "com.trail.sample.nativeios"
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    static func assembler(
        configuration: CrashAssembler.Configuration = .default,
        known: Set<String> = []
    ) -> CrashAssembler {
        let counter = CrashIDCounter()
        return CrashAssembler(
            deviceID: device,
            configuration: configuration,
            knownSystemReportIDs: known,
            makeID: { _ in counter.next() }
        )
    }

    static func exit(pid: Int32 = 42, app: String? = app, at offset: TimeInterval) -> CrashEvidence {
        .processExited(CrashProcessExit(
            pid: pid,
            applicationID: app,
            processName: "Trail Native Sample iOS",
            at: t0.addingTimeInterval(offset),
            source: CrashSource(kind: .processExit, reference: "pid \(pid)", capturedAt: t0.addingTimeInterval(offset))
        ))
    }

    static func swiftSignal(pid: Int32 = 42, at offset: TimeInterval) -> CrashEvidence {
        .logSignal(CrashLogSignal(
            pid: pid,
            processName: "Trail Native Sample iOS",
            at: t0.addingTimeInterval(offset),
            kind: .swiftFatal,
            message: "CrashFixtureView.swift:76: Fatal error: TRAIL-CRASH-V1:swift-fatal",
            source: CrashSource(kind: .processLog, excerpt: "raw", capturedAt: t0.addingTimeInterval(offset))
        ))
    }

    static func report(
        id: String = "5B5352F5-4D41-4DF8-BCD8-4E573BD618C6",
        pid: Int32 = 42,
        app: String? = app,
        at offset: TimeInterval,
        role: CrashProcessRole = .application
    ) -> CrashSystemReport {
        CrashSystemReport(
            systemReportID: id,
            pid: pid,
            processName: "Trail Native Sample iOS",
            applicationID: app,
            processRole: role,
            occurredAt: t0.addingTimeInterval(offset),
            kind: .signal,
            exception: CrashException(type: "EXC_BREAKPOINT", signal: "SIGTRAP"),
            crashedThread: CrashThread(index: 0, queue: "com.apple.main-thread", frames: [
                CrashFrame(index: 0, image: "libswiftCore.dylib", symbol: "_assertionFailure(_:_:file:line:flags:)"),
                CrashFrame(index: 1, symbol: "static CrashTrigger.fire(_:)", file: "CrashFixtureView.swift", line: 76),
            ]),
            source: CrashSource(kind: .systemReport, reference: "/tmp/x.ips", capturedAt: t0.addingTimeInterval(offset + 3))
        )
    }

    static func fatalExit(
        pid: Int32 = 42,
        signal: Int32? = 11,
        coreDump: Bool? = nil,
        at offset: TimeInterval
    ) -> CrashEvidence {
        .processExited(CrashProcessExit(
            pid: pid,
            applicationID: app,
            processName: "Trail Native Sample iOS",
            at: t0.addingTimeInterval(offset),
            source: CrashSource(kind: .processExit, reference: "\(pid)", capturedAt: t0.addingTimeInterval(offset)),
            terminatingSignal: signal,
            coreDumpCreated: coreDump
        ))
    }

    @Test("An exit the platform says ended by a fatal signal is a provisional crash at once")
    func fatalSignalExitIsACrash() {
        var assembler = Self.assembler()
        let changes = assembler.ingest(Self.fatalExit(at: 0), now: Self.t0)
        guard case let .created(report) = changes.first, changes.count == 1 else {
            Issue.record("expected a created crash")
            return
        }
        #expect(report.completeness == .provisional)
        #expect(report.pendingReason == .awaitingSystemReport)
        #expect(report.pid == 42)
        #expect(report.sources.map(\.kind) == [.processExit])
        #expect(assembler.drainDroppedExits().isEmpty)
    }

    @Test("A core dump with SIGKILL is a crash at once")
    func coreDumpExitIsACrash() {
        var assembler = Self.assembler()
        let changes = assembler.ingest(Self.fatalExit(signal: 9, coreDump: true, at: 0), now: Self.t0)
        #expect(changes.first?.report.completeness == .provisional)
    }

    @Test("The report that lands after a fatal exit completes that crash: one crash, no second")
    func reportAfterFatalExitAttaches() {
        var assembler = Self.assembler()
        guard case let .created(created) = assembler.ingest(Self.fatalExit(at: 0), now: Self.t0).first else {
            Issue.record("expected a created crash")
            return
        }
        let changes = assembler.ingest(.systemReport(Self.report(at: -0.5), discovery: .live), now: Self.t0.addingTimeInterval(2))
        #expect(changes.count == 1)
        guard case let .updated(report) = changes.first else {
            Issue.record("expected the crash to be updated, not a new one")
            return
        }
        #expect(report.id == created.id)
        #expect(report.completeness == .complete)
        #expect(report.systemReportID == "5B5352F5-4D41-4DF8-BCD8-4E573BD618C6")
        #expect(report.sources.map(\.kind) == [.processExit, .systemReport])
    }

    @Test("SIGKILL alone stays an exit with no crash; with a report it is one complete crash")
    func killedExit() {
        var alone = Self.assembler()
        #expect(alone.ingest(Self.fatalExit(signal: 9, at: 0), now: Self.t0).isEmpty)
        #expect(alone.tick(now: Self.t0.addingTimeInterval(120)).isEmpty)
        #expect(alone.drainDroppedExits().count == 1)

        var withReport = Self.assembler()
        #expect(withReport.ingest(Self.fatalExit(signal: 9, at: 0), now: Self.t0).isEmpty)
        let changes = withReport.ingest(.systemReport(Self.report(at: -0.5), discovery: .live), now: Self.t0.addingTimeInterval(2))
        guard case let .created(report) = changes.first else {
            Issue.record("expected a created crash")
            return
        }
        #expect(report.completeness == .complete)
    }

    @Test("A fatal exit Trail asked for is still never a crash")
    func askedFatalExit() {
        var assembler = Self.assembler()
        let token = assembler.beginExpectedExit(applicationID: Self.app, at: Self.t0.addingTimeInterval(-1))
        _ = token
        #expect(assembler.ingest(Self.fatalExit(at: 0), now: Self.t0).isEmpty)
    }

    @Test("A death is a provisional crash at once, with the message the process logged before dying")
    func provisionalWithEarlierMessage() {
        var assembler = Self.assembler()
        #expect(assembler.ingest(Self.swiftSignal(at: -0.2), now: Self.t0).isEmpty)
        let changes = assembler.ingest(Self.exit(at: 0), now: Self.t0)
        #expect(changes.count == 1)
        guard case let .created(report) = changes.first else {
            Issue.record("expected a created crash")
            return
        }
        #expect(report.completeness == .provisional)
        #expect(report.pendingReason == .awaitingSystemReport)
        #expect(report.kind == .swiftFatal)
        #expect(report.message == "CrashFixtureView.swift:76: Fatal error: TRAIL-CRASH-V1:swift-fatal")
        #expect(report.discovery == .live)
        #expect(report.sources.map(\.kind) == [.processExit, .processLog])
    }

    @Test("Device order: the log line read just after the exit time, the exit noticed later, the report last")
    func signalReadAfterExitTime() {
        var assembler = Self.assembler()
        // The log stream delivers the line first; it is stamped when read, a few ms after the
        // process died. The exit is noticed 0.3 s later (settle), stamped with the death time.
        #expect(assembler.ingest(Self.swiftSignal(at: 0.008), now: Self.t0.addingTimeInterval(0.008)).isEmpty)
        let created = assembler.ingest(Self.exit(at: 0), now: Self.t0.addingTimeInterval(0.3))
        guard case let .created(report) = created.first else {
            Issue.record("expected a created crash")
            return
        }
        #expect(report.kind == .swiftFatal)
        #expect(report.message != nil)
        // The .ips writes the time in whole seconds: before the exit.
        let changes = assembler.ingest(.systemReport(Self.report(at: -0.68), discovery: .live), now: Self.t0.addingTimeInterval(1.6))
        #expect(changes.first?.report.kind == .swiftFatal)
        #expect(changes.first?.report.completeness == .complete)
    }

    @Test("A fatal that names no package and no process is a system crash, never an app's")
    func fatalWithoutIdentityIsNotAnApplicationCrash() {
        var assembler = Self.assembler()
        let nameless = CrashEvidence.logSignal(CrashLogSignal(
            pid: 24837,
            at: Self.t0,
            kind: .javaException,
            message: "java.lang.RuntimeException: could not connect",
            isFatal: true,
            source: CrashSource(kind: .processLog, excerpt: "raw", capturedAt: Self.t0)
        ))
        let created = assembler.ingest(nameless, now: Self.t0).first?.report
        #expect(created?.processRole == .system)
    }

    @Test("A late signal without a pid never attaches to an earlier exit of the same app")
    func latePidlessSignalStaysOut() {
        var assembler = Self.assembler()
        let pidless = CrashEvidence.logSignal(CrashLogSignal(
            pid: nil,
            applicationID: Self.app,
            at: Self.t0.addingTimeInterval(3),
            kind: .jsFatal,
            message: "late",
            source: CrashSource(kind: .processLog, excerpt: "raw", capturedAt: Self.t0.addingTimeInterval(3))
        ))
        _ = assembler.ingest(pidless, now: Self.t0.addingTimeInterval(3))
        #expect(assembler.ingest(Self.exit(at: 0), now: Self.t0.addingTimeInterval(3.3)).isEmpty)
    }

    @Test("The system report completes the provisional crash: same pid and app, time that fits")
    func completesWithMatchingReport() {
        var assembler = Self.assembler()
        _ = assembler.ingest(Self.swiftSignal(at: -0.2), now: Self.t0)
        let created = assembler.ingest(Self.exit(at: 0), now: Self.t0).first?.report
        let changes = assembler.ingest(.systemReport(Self.report(at: -0.1), discovery: .live), now: Self.t0.addingTimeInterval(3))
        guard case let .updated(report) = changes.first else {
            Issue.record("expected the crash to be updated")
            return
        }
        #expect(report.id == created?.id)
        #expect(report.completeness == .complete)
        #expect(report.pendingReason == nil)
        // swift_fatal from the log outranks the report's bare signal.
        #expect(report.kind == .swiftFatal)
        #expect(report.message == "CrashFixtureView.swift:76: Fatal error: TRAIL-CRASH-V1:swift-fatal")
        #expect(report.exception?.signal == "SIGTRAP")
        #expect(report.crashedThread?.frames.count == 2)
        #expect(report.systemReportID == "5B5352F5-4D41-4DF8-BCD8-4E573BD618C6")
        #expect(report.sources.last?.kind == .systemReport)
    }

    @Test("A report of another pid or another app never completes the crash, whatever the time")
    func neverMatchesByTimeAlone() {
        var assembler = Self.assembler()
        _ = assembler.ingest(Self.exit(pid: 42, at: 0), now: Self.t0)
        let otherPID = assembler.ingest(.systemReport(Self.report(id: "A", pid: 43, at: 0), discovery: .live), now: Self.t0)
        #expect(otherPID.count == 1)
        if case let .created(report) = otherPID.first {
            #expect(report.pid == 43)
            #expect(report.completeness == .complete)
        } else {
            Issue.record("a report that matches nothing is its own crash")
        }
        let otherApp = assembler.ingest(.systemReport(Self.report(id: "B", pid: 42, app: "com.other", at: 0), discovery: .live), now: Self.t0)
        if case .created = otherApp.first {} else { Issue.record("another app's report is its own crash") }
    }

    @Test("The next deadline is the earliest pending exit or provisional crash, and nil once nothing waits")
    func nextDeadline() {
        var assembler = Self.assembler(configuration: .init(reportDeadline: 10))
        #expect(assembler.nextDeadline() == nil)
        // An exit with no evidence waits for its deadline.
        _ = assembler.ingest(Self.exit(pid: 7, at: 2), now: Self.t0)
        #expect(assembler.nextDeadline() == Self.t0.addingTimeInterval(12))
        // A provisional crash born earlier brings the deadline forward.
        _ = assembler.ingest(Self.swiftSignal(at: -0.1), now: Self.t0)
        _ = assembler.ingest(Self.exit(at: 0), now: Self.t0)
        #expect(assembler.nextDeadline() == Self.t0.addingTimeInterval(10))
        // Its report completes it: only the pending exit still waits.
        _ = assembler.ingest(.systemReport(Self.report(at: 0), discovery: .live), now: Self.t0.addingTimeInterval(1))
        #expect(assembler.nextDeadline() == Self.t0.addingTimeInterval(12))
        _ = assembler.tick(now: Self.t0.addingTimeInterval(12))
        #expect(assembler.nextDeadline() == nil)
    }

    @Test("Past the deadline a provisional crash says its report was not found, and a late report still completes it")
    func deadlineThenLateReport() {
        var assembler = Self.assembler(configuration: .init(reportDeadline: 10))
        _ = assembler.ingest(Self.swiftSignal(at: -0.1), now: Self.t0)
        _ = assembler.ingest(Self.exit(at: 0), now: Self.t0)
        #expect(assembler.tick(now: Self.t0.addingTimeInterval(5)).isEmpty)
        let expired = assembler.tick(now: Self.t0.addingTimeInterval(10))
        #expect(expired.first?.report.pendingReason == .systemReportNotFound)
        #expect(expired.first?.report.completeness == .provisional)
        #expect(assembler.tick(now: Self.t0.addingTimeInterval(11)).isEmpty)
        let late = assembler.ingest(.systemReport(Self.report(at: 0), discovery: .live), now: Self.t0.addingTimeInterval(20))
        #expect(late.first?.report.completeness == .complete)
    }

    @Test("An exit Trail asked for is never a crash, nor is a report of that pid afterwards")
    func expectedExitIsNotACrash() {
        var assembler = Self.assembler()
        let token = assembler.beginExpectedExit(applicationID: Self.app, at: Self.t0)
        #expect(assembler.ingest(Self.exit(at: 0.3), now: Self.t0.addingTimeInterval(0.3)).isEmpty)
        assembler.settleExpectedExit(token, at: Self.t0.addingTimeInterval(0.5))
        #expect(assembler.ingest(.systemReport(Self.report(at: 0.3), discovery: .live), now: Self.t0.addingTimeInterval(4)).isEmpty)
        // After the grace, the same app crashing again is a crash.
        _ = assembler.ingest(Self.swiftSignal(pid: 50, at: 9.9), now: Self.t0.addingTimeInterval(9.9))
        let later = assembler.ingest(Self.exit(pid: 50, at: 10), now: Self.t0.addingTimeInterval(10))
        #expect(later.count == 1)
    }

    @Test("A device-wide expected exit covers every app; an app's covers only that app")
    func expectedExitScope() {
        var book = ExpectedExitBook()
        let token = book.begin(applicationID: "com.a", at: Self.t0)
        #expect(book.covers(applicationID: "com.a", processStartedAt: nil, at: Self.t0.addingTimeInterval(1)))
        #expect(!book.covers(applicationID: "com.b", processStartedAt: nil, at: Self.t0.addingTimeInterval(1)))
        #expect(!book.covers(applicationID: nil, processStartedAt: nil, at: Self.t0.addingTimeInterval(1)))
        book.settle(token, at: Self.t0.addingTimeInterval(2), grace: 2)
        #expect(book.covers(applicationID: "com.a", processStartedAt: nil, at: Self.t0.addingTimeInterval(4)))
        #expect(!book.covers(applicationID: "com.a", processStartedAt: nil, at: Self.t0.addingTimeInterval(4.1)))
        _ = book.begin(applicationID: nil, at: Self.t0)
        #expect(book.covers(applicationID: "com.b", processStartedAt: nil, at: Self.t0.addingTimeInterval(1)))
        #expect(book.covers(applicationID: nil, processStartedAt: nil, at: Self.t0.addingTimeInterval(1)))
    }

    @Test("An expected exit covers only a process that already ran when Trail asked")
    func expectedExitCoversOnlyEarlierProcesses() {
        var book = ExpectedExitBook()
        _ = book.begin(applicationID: "com.a", at: Self.t0)
        #expect(book.covers(applicationID: "com.a", processStartedAt: Self.t0.addingTimeInterval(-60), at: Self.t0.addingTimeInterval(1)))
        #expect(!book.covers(applicationID: "com.a", processStartedAt: Self.t0.addingTimeInterval(0.5), at: Self.t0.addingTimeInterval(1)))
    }

    @Test("A relaunched app that crashes right after the relaunch is a crash; the old process's exit is not")
    func relaunchedAppCrashIsACrash() {
        var assembler = Self.assembler()
        _ = assembler.ingest(.processStarted(CrashProcessStart(
            pid: 42, applicationID: Self.app, processName: "P", at: Self.t0.addingTimeInterval(-60)
        )), now: Self.t0.addingTimeInterval(-60))
        let token = assembler.beginExpectedExit(applicationID: Self.app, at: Self.t0)
        #expect(assembler.ingest(Self.exit(pid: 42, at: 0.2), now: Self.t0.addingTimeInterval(0.2)).isEmpty)
        _ = assembler.ingest(.processStarted(CrashProcessStart(
            pid: 43, applicationID: Self.app, processName: "P", at: Self.t0.addingTimeInterval(0.4)
        )), now: Self.t0.addingTimeInterval(0.4))
        assembler.settleExpectedExit(token, at: Self.t0.addingTimeInterval(0.5))
        _ = assembler.ingest(Self.swiftSignal(pid: 43, at: 1.1), now: Self.t0.addingTimeInterval(1.1))
        let crash = assembler.ingest(Self.exit(pid: 43, at: 1.2), now: Self.t0.addingTimeInterval(1.2))
        #expect(crash.count == 1)
        #expect(crash.first?.report.pid == 43)
    }

    @Test("A deleted crash stops changing and its late report does not make it again")
    func forgottenCrashStaysGone() throws {
        var assembler = Self.assembler()
        _ = assembler.ingest(Self.swiftSignal(at: -0.1), now: Self.t0)
        let created = assembler.ingest(Self.exit(at: 0), now: Self.t0)
        let id = try #require(created.first?.report.id)
        assembler.forget(crashIDs: [id])
        #expect(assembler.tick(now: Self.t0.addingTimeInterval(31)).isEmpty)
        let late = Self.report(at: 0.5)
        #expect(assembler.belongsToForgotten(late))
        #expect(assembler.ingest(.systemReport(late, discovery: .live), now: Self.t0.addingTimeInterval(32)).isEmpty)
        #expect(assembler.ingest(Self.swiftSignal(at: 0.5), now: Self.t0.addingTimeInterval(32)).isEmpty)
        #expect(assembler.trackedReport(id: id) == nil)
    }

    @Test("A report already in the collection is ignored; history reports come in as history")
    func dedupAndHistory() {
        var assembler = Self.assembler(known: ["OLD"])
        #expect(assembler.ingest(.systemReport(Self.report(id: "OLD", at: -100), discovery: .history), now: Self.t0).isEmpty)
        let fresh = assembler.ingest(.systemReport(Self.report(id: "NEW", at: -100, role: .system), discovery: .history), now: Self.t0)
        #expect(fresh.first?.report.discovery == .history)
        #expect(fresh.first?.report.processRole == .system)
        #expect(fresh.first?.report.completeness == .complete)
        #expect(assembler.ingest(.systemReport(Self.report(id: "NEW", at: -100), discovery: .history), now: Self.t0).isEmpty)
    }

    @Test("A second notice of the same death adds nothing")
    func duplicateExit() {
        var assembler = Self.assembler()
        _ = assembler.ingest(Self.swiftSignal(at: -0.1), now: Self.t0)
        #expect(assembler.ingest(Self.exit(at: 0), now: Self.t0).count == 1)
        #expect(assembler.ingest(Self.exit(at: 1), now: Self.t0.addingTimeInterval(1)).isEmpty)
    }

    @Test("A crash log long before the death is not evidence; one right after makes the exit a crash")
    func signalWindow() {
        var assembler = Self.assembler()
        _ = assembler.ingest(Self.swiftSignal(at: -60), now: Self.t0.addingTimeInterval(-60))
        #expect(assembler.ingest(Self.exit(at: 0), now: Self.t0).isEmpty)
        let late = assembler.ingest(Self.swiftSignal(at: 1), now: Self.t0.addingTimeInterval(1))
        guard case let .created(report) = late.first else {
            Issue.record("the late crash log should make the exit a crash")
            return
        }
        #expect(report.kind == .swiftFatal)
        #expect(report.occurredAt == Self.t0)
        #expect(report.sources.map(\.kind) == [.processExit, .processLog])
    }

    @Test("An exit with no crash evidence is not a crash and is dropped at the deadline")
    func bareExitDropped() {
        var assembler = Self.assembler(configuration: .init(reportDeadline: 10))
        #expect(assembler.ingest(Self.exit(at: 0), now: Self.t0).isEmpty)
        #expect(assembler.tick(now: Self.t0.addingTimeInterval(5)).isEmpty)
        #expect(assembler.drainDroppedExits().isEmpty)
        #expect(assembler.tick(now: Self.t0.addingTimeInterval(10)).isEmpty)
        #expect(assembler.drainDroppedExits().map(\.pid) == [42])
        #expect(assembler.drainDroppedExits().isEmpty)
    }

    @Test("The system report of an exit with no other evidence makes one complete crash born at the exit")
    func reportPromotesPendingExit() {
        var assembler = Self.assembler()
        #expect(assembler.ingest(Self.exit(at: 0), now: Self.t0).isEmpty)
        let changes = assembler.ingest(.systemReport(Self.report(at: -0.1), discovery: .live), now: Self.t0.addingTimeInterval(3))
        guard case let .created(report) = changes.first else {
            Issue.record("the report should make the exit a crash")
            return
        }
        #expect(report.completeness == .complete)
        #expect(report.occurredAt == Self.t0)
        #expect(report.sources.map(\.kind) == [.processExit, .systemReport])
        #expect(assembler.tick(now: Self.t0.addingTimeInterval(60)).isEmpty)
        #expect(assembler.drainDroppedExits().isEmpty)
    }

    @Test("Kind only rises")
    func kindOnlyRises() {
        #expect(CrashKind.unknown.raised(to: .signal) == .signal)
        #expect(CrashKind.swiftFatal.raised(to: .signal) == .swiftFatal)
        #expect(CrashKind.objcException.raised(to: .jsFatal) == .jsFatal)
        #expect(CrashKind.jsFatal.raised(to: .unknown) == .jsFatal)
    }

    @Test("The summary keeps the leading frames, then frames with a source location, and a bounded message")
    func summary() {
        var frames = (0..<20).map { CrashFrame(index: $0, symbol: "f\($0)") }
        frames[15] = CrashFrame(index: 15, symbol: "app", file: "App.swift", line: 9)
        let report = CrashReport(
            id: "X", deviceID: Self.device, applicationID: Self.app, processName: "P", pid: 1,
            processRole: .application, discovery: .live, kind: .signal, completeness: .complete,
            occurredAt: Self.t0, message: String(repeating: "é", count: 2_000),
            crashedThread: CrashThread(index: 0, frames: frames)
        )
        let summary = CrashReportSummary(report)
        #expect(summary.frames.map(\.index) == [0, 1, 2, 3, 4, 5, 6, 7, 15])
        #expect((summary.message?.utf8.count ?? 0) <= CrashReportSummary.maximumMessageBytes)
        #expect(summary.headline.hasPrefix("é"))
    }
}

/// A deterministic id source for tests.
final class CrashIDCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> String {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return "CRASH\(value)"
    }
}
