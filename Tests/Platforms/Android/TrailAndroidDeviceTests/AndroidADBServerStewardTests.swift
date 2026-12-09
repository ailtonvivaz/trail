import Foundation
import Synchronization
import Testing
import TrailAndroidShared
import TrailRuntime

@testable import TrailAndroidDevice

/// The adb server as processes: who listens on 5037 and which processes still run.
private final class FakeProcesses: AndroidProcessInspecting, Sendable {
    let me = AndroidProcessIdentity(pid: 10, startedAt: Date(timeIntervalSince1970: 1_000))
    let listening = Mutex<Int32?>(500)
    let running = Mutex<Set<AndroidProcessIdentity>>([])
    /// When each server process started; a PID not listed started "just now" (after any `since`).
    let startTimes = Mutex<[Int32: Date]>([:])

    func startTime(of pid: Int32) -> Date? { startTimes.withLock { $0[pid] } ?? .distantFuture }

    var current: AndroidProcessIdentity { me }

    func listeningADBServerPID() async -> Int32? { listening.withLock { $0 } }

    func isRunning(_ process: AndroidProcessIdentity) -> Bool {
        process == me || running.withLock { $0.contains(process) }
    }
}

/// `adb kill-server` / `start-server`: the new server gets the next PID.
private final class FakeADB: AndroidCommandExecuting, Sendable {
    let calls = Mutex<[[String]]>([])
    let startFails = Mutex(false)
    /// How many `start-server` calls lose the race to another program: that one's server is already up, so
    /// ours exits 255 and the listener is the other program's (PID 777).
    let racesLost = Mutex(0)
    /// How many `start-server` calls find another program's server already up: ours exits 0 (adb does when a
    /// server answers) and the listener (PID 888) started long before our command.
    let alreadyUp = Mutex(0)
    let processes: FakeProcesses

    init(processes: FakeProcesses) { self.processes = processes }

    func run(_ command: AndroidCommand, timeoutNanoseconds _: UInt64) async throws -> AndroidCommandResult {
        calls.withLock { $0.append(command.arguments) }
        switch command.arguments {
        case ["kill-server"]:
            processes.listening.withLock { $0 = nil }
        case ["start-server"]:
            if racesLost.withLock({ lost in
                guard lost > 0 else { return false }
                lost -= 1
                return true
            }) {
                processes.listening.withLock { $0 = 777 }
                return AndroidCommandResult(termination: .exited(255), standardOutput: "", standardError: "")
            }
            if alreadyUp.withLock({ left in
                guard left > 0 else { return false }
                left -= 1
                return true
            }) {
                processes.listening.withLock { $0 = 888 }
                processes.startTimes.withLock { $0[888] = Date(timeIntervalSince1970: 1) }
                return AndroidCommandResult(termination: .exited(0), standardOutput: "", standardError: "")
            }
            if startFails.withLock({ $0 }) {
                return AndroidCommandResult(termination: .exited(1), standardOutput: "", standardError: "failed")
            }
            processes.listening.withLock { $0 = 501 }
        default:
            break
        }
        return AndroidCommandResult(termination: .exited(0), standardOutput: "", standardError: "")
    }
}

@Suite("adb server steward")
struct AndroidADBServerStewardTests {
    private let processes = FakeProcesses()
    private let file = FileManager.default.temporaryDirectory
        .appendingPathComponent("adb-steward-\(UUID().uuidString)/adb-server.json")

    private func steward(
        adbPath: String? = "/sdk/adb",
        anotherTrailUsesADB: Bool = false
    ) -> (AndroidADBServerSteward, FakeADB) {
        let adb = FakeADB(processes: processes)
        let steward = AndroidADBServerSteward(
            adbPath: adbPath,
            executor: adb,
            store: AndroidADBServerRecordStore(file: file),
            processes: processes,
            anotherTrailUsesADB: { anotherTrailUsesADB }
        )
        return (steward, adb)
    }

    @Test("restart stops and starts the server from this daemon and records it as the starter")
    func restartRecordsThisDaemon() async throws {
        let (steward, adb) = steward()
        #expect(await steward.starter() == .otherProgram)
        try await steward.restart()
        #expect(adb.calls.withLock { $0 } == [["kill-server"], ["start-server"]])
        #expect(AndroidADBServerRecordStore(file: file).read()
            == AndroidADBServerRecord(serverPID: 501, starter: processes.me))
        #expect(await steward.starter() == .thisTrail)
    }

    @Test("a server that did not start again is an error and leaves no record")
    func restartFailure() async throws {
        let (steward, adb) = steward()
        adb.startFails.withLock { $0 = true }
        await #expect(throws: TrailError.self) { try await steward.restart() }
        #expect(AndroidADBServerRecordStore(file: file).read() == nil)
    }

    @Test("a start that lost the race to another program is tried again and the record names the server that won for us")
    func restartRetriesAfterLosingTheRace() async throws {
        let (steward, adb) = steward()
        adb.racesLost.withLock { $0 = 1 }
        try await steward.restart()
        #expect(adb.calls.withLock { $0 } == [["kill-server"], ["start-server"], ["kill-server"], ["start-server"]])
        #expect(AndroidADBServerRecordStore(file: file).read()
            == AndroidADBServerRecord(serverPID: 501, starter: processes.me))
    }

    @Test("losing the race every time is an error and never records another program's server as Trail's")
    func restartGivesUpAfterLosingTheRace() async throws {
        let (steward, adb) = steward()
        adb.racesLost.withLock { $0 = 99 }
        await #expect(throws: TrailError.self) { try await steward.restart() }
        #expect(adb.calls.withLock { $0.filter { $0 == ["start-server"] }.count } == 3)
        #expect(AndroidADBServerRecordStore(file: file).read() == nil)
    }

    @Test("a server that was already up before Trail's start is another program's: never recorded as Trail's")
    func serverOlderThanOurStartIsNotOurs() async throws {
        let (steward, _) = steward()
        processes.startTimes.withLock { $0[500] = Date(timeIntervalSince1970: 1_000) }
        #expect(await steward.recordStartedServer(since: Date(timeIntervalSince1970: 1_500)) == false)
        #expect(AndroidADBServerRecordStore(file: file).read() == nil)
    }

    @Test("a start that exits 0 because another program's server already answered is not a restart")
    func restartRefusesAnotherProgramsServer() async throws {
        let (steward, adb) = steward()
        adb.alreadyUp.withLock { $0 = 99 }
        await #expect(throws: TrailError.self) { try await steward.restart() }
        #expect(AndroidADBServerRecordStore(file: file).read() == nil)
    }

    @Test("the automatic restart kills once: losing the race never kills the winner's server")
    func automaticRestartNeverKillsTwice() async throws {
        let gone = AndroidProcessIdentity(pid: 20, startedAt: Date(timeIntervalSince1970: 900))
        try AndroidADBServerRecordStore(file: file).write(AndroidADBServerRecord(serverPID: 500, starter: gone))
        let (steward, adb) = steward()
        adb.racesLost.withLock { $0 = 99 }
        #expect(await steward.restartIfLeftByTrail() == false)
        #expect(adb.calls.withLock { $0 } == [["kill-server"], ["start-server"]])
        #expect(await steward.starter() == .otherProgram)
    }

    @Test("without an SDK adb there is nothing to restart with")
    func restartWithoutADB() async throws {
        let (steward, _) = steward(adbPath: nil)
        await #expect(throws: TrailError.self) { try await steward.restart() }
    }

    @Test("a server this daemon started is recorded after its own start")
    func recordsOwnStart() async throws {
        let (steward, _) = steward()
        processes.startTimes.withLock { $0[500] = Date(timeIntervalSince1970: 2_000) }
        #expect(await steward.recordStartedServer(since: Date(timeIntervalSince1970: 1_500)) == true)
        #expect(AndroidADBServerRecordStore(file: file).read()
            == AndroidADBServerRecord(serverPID: 500, starter: processes.me))
    }

    @Test("a server left by a Trail daemon that quit is restarted without asking, once")
    func automaticRestartWhenTrailGone() async throws {
        let gone = AndroidProcessIdentity(pid: 20, startedAt: Date(timeIntervalSince1970: 900))
        try AndroidADBServerRecordStore(file: file).write(AndroidADBServerRecord(serverPID: 500, starter: gone))
        let (steward, adb) = steward()
        #expect(await steward.restartIfLeftByTrail() == true)
        #expect(adb.calls.withLock { $0 } == [["kill-server"], ["start-server"]])
        // Now this daemon started it: nothing more to do by itself.
        #expect(await steward.restartIfLeftByTrail() == false)
        #expect(adb.calls.withLock { $0.count } == 2)
    }

    @Test("a server of another program or of a running Trail is never restarted by itself")
    func noAutomaticRestartOtherwise() async throws {
        let (steward, adb) = steward()
        #expect(await steward.restartIfLeftByTrail() == false)
        let running = AndroidProcessIdentity(pid: 30, startedAt: Date(timeIntervalSince1970: 950))
        processes.running.withLock { $0.insert(running) }
        try AndroidADBServerRecordStore(file: file).write(AndroidADBServerRecord(serverPID: 500, starter: running))
        #expect(await steward.restartIfLeftByTrail() == false)
        #expect(adb.calls.withLock { $0 }.isEmpty)
    }

    @Test("a server left by a quit Trail is kept while another Trail drives an Android device through it")
    func noAutomaticRestartWhileAnotherTrailUsesADB() async throws {
        let gone = AndroidProcessIdentity(pid: 20, startedAt: Date(timeIntervalSince1970: 900))
        try AndroidADBServerRecordStore(file: file).write(AndroidADBServerRecord(serverPID: 500, starter: gone))
        let (steward, adb) = steward(anotherTrailUsesADB: true)
        #expect(await steward.restartIfLeftByTrail() == false)
        #expect(adb.calls.withLock { $0 }.isEmpty)
        // The restart the person agreed to still runs.
        try await steward.restart()
        #expect(adb.calls.withLock { $0 } == [["kill-server"], ["start-server"]])
    }
}
