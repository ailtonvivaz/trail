import Foundation
import Synchronization
import Testing
import TrailAndroidShared
import TrailRuntime

@testable import TrailAndroidDevice

private final class FakeProcesses: AndroidProcessInspecting, Sendable {
    let me = AndroidProcessIdentity(pid: 10, startedAt: Date(timeIntervalSince1970: 1_000))
    let listening = Mutex<Int32?>(500)
    let running = Mutex<Set<AndroidProcessIdentity>>([])

    var current: AndroidProcessIdentity { me }
    func listeningADBServerPID() async -> Int32? { listening.withLock { $0 } }
    func startTime(of _: Int32) -> Date? { .distantFuture }
    func isRunning(_ process: AndroidProcessIdentity) -> Bool {
        process == me || running.withLock { $0.contains(process) }
    }
}

private final class FakeADB: AndroidCommandExecuting, Sendable {
    let calls = Mutex<[[String]]>([])
    let processes: FakeProcesses

    init(processes: FakeProcesses) { self.processes = processes }

    func run(_ command: AndroidCommand, timeoutNanoseconds _: UInt64) async throws -> AndroidCommandResult {
        calls.withLock { $0.append(command.arguments) }
        switch command.arguments {
        case ["kill-server"]: processes.listening.withLock { $0 = nil }
        case ["start-server"]: processes.listening.withLock { $0 = 501 }
        default: break
        }
        return AndroidCommandResult(termination: .exited(0), standardOutput: "", standardError: "")
    }
}

private final class FakeEvidence: AndroidLocalNetworkEvidenceSource, Sendable {
    let current = Mutex(AndroidLocalNetworkEvidence.none)
    let resets = Mutex(0)
    let continuation: AsyncStream<Void>.Continuation
    let stream: AsyncStream<Void>

    init(_ evidence: AndroidLocalNetworkEvidence) {
        current.withLock { $0 = evidence }
        (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    func localNetworkEvidence() async -> AndroidLocalNetworkEvidence { current.withLock { $0 } }
    func changes() async -> AsyncStream<Void> { stream }
    func resetLocalNetworkEvidence() async {
        resets.withLock { $0 += 1 }
        current.withLock { $0 = .none }
    }
}

@Suite("Android local network recovery (D6)", .timeLimit(.minutes(1)))
struct AndroidLocalNetworkRecoveryTests {
    private static let denied = AndroidLocalNetworkEvidence.denied(Date(timeIntervalSince1970: 1_800_000_000))
    private let processes = FakeProcesses()
    private let file = FileManager.default.temporaryDirectory
        .appendingPathComponent("adb-recovery-\(UUID().uuidString)/adb-server.json")

    private func recovery(evidence: AndroidLocalNetworkEvidence, record: AndroidADBServerRecord?)
        throws -> (AndroidLocalNetworkRecovery, FakeADB, FakeEvidence)
    {
        let store = AndroidADBServerRecordStore(file: file)
        if let record { try store.write(record) }
        let adb = FakeADB(processes: processes)
        let source = FakeEvidence(evidence)
        let steward = AndroidADBServerSteward(
            adbPath: "/sdk/adb", executor: adb, store: store, processes: processes
        )
        return (AndroidLocalNetworkRecovery(steward: steward, evidence: source), adb, source)
    }

    private var goneTrail: AndroidADBServerRecord {
        AndroidADBServerRecord(
            serverPID: 500,
            starter: AndroidProcessIdentity(pid: 99, startedAt: Date(timeIntervalSince1970: 500))
        )
    }

    @Test("A denial with a server left by a quit Trail restarts it once and clears the evidence")
    func trailGoneRestarts() async throws {
        let (recovery, adb, source) = try recovery(evidence: Self.denied, record: goneTrail)
        await recovery.evaluate()
        #expect(adb.calls.withLock { $0 } == [["kill-server"], ["start-server"]])
        #expect(source.resets.withLock { $0 } == 1)
        // The new server is this daemon's: a denial again does not restart it.
        source.current.withLock { $0 = Self.denied }
        await recovery.evaluate()
        #expect(adb.calls.withLock { $0.count } == 2)
        #expect(source.resets.withLock { $0 } == 1)
    }

    @Test("A server another program started is never restarted by itself")
    func otherProgramWaits() async throws {
        let (recovery, adb, source) = try recovery(evidence: Self.denied, record: nil)
        await recovery.evaluate()
        #expect(adb.calls.withLock { $0.isEmpty })
        #expect(source.resets.withLock { $0 } == 0)
    }

    @Test("Without a denial nothing restarts, whatever left the server")
    func noDenialNoRestart() async throws {
        for evidence in [AndroidLocalNetworkEvidence.none, .reachable] {
            let (recovery, adb, _) = try recovery(evidence: evidence, record: goneTrail)
            await recovery.evaluate()
            #expect(adb.calls.withLock { $0.isEmpty })
        }
    }

    @Test("The restart the person agreed to restarts any server and clears the evidence")
    func manualRestart() async throws {
        let (recovery, adb, source) = try recovery(evidence: Self.denied, record: nil)
        try await recovery.restartNow()
        #expect(adb.calls.withLock { $0 } == [["kill-server"], ["start-server"]])
        #expect(source.resets.withLock { $0 } == 1)
        #expect(await source.localNetworkEvidence() == AndroidLocalNetworkEvidence.none)
    }

    @Test("The restart is offered only for a denial and a server that is not this Trail's")
    func restartOffer() async throws {
        let (other, _, _) = try recovery(evidence: Self.denied, record: nil)
        #expect(await other.isRestartOffered())
        let (gone, _, _) = try recovery(evidence: Self.denied, record: goneTrail)
        #expect(await gone.isRestartOffered())
        let mine = AndroidADBServerRecord(serverPID: 500, starter: processes.me)
        let (own, _, _) = try recovery(evidence: Self.denied, record: mine)
        #expect(await own.isRestartOffered() == false)
        let (clean, _, _) = try recovery(evidence: .none, record: nil)
        #expect(await clean.isRestartOffered() == false)
    }

    @Test("The started loop reacts to an evidence change")
    func loopReacts() async throws {
        let (recovery, adb, source) = try recovery(evidence: .none, record: goneTrail)
        recovery.start()
        recovery.start()
        defer { recovery.stop() }
        source.current.withLock { $0 = Self.denied }
        source.continuation.yield()
        for _ in 0 ..< 100 where source.resets.withLock({ $0 }) == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(source.resets.withLock { $0 } == 1)
        #expect(adb.calls.withLock { $0 } == [["kill-server"], ["start-server"]])
    }
}
