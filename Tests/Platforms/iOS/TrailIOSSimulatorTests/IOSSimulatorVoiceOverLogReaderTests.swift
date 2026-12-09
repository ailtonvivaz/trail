import Foundation
import Synchronization
import Testing
import TrailIOSShared
import TrailRuntime

@testable import TrailIOSSimulator

/// The simulator's VoiceOver speech source: the `log stream` ndjson of the `vot` process fed to the shared journal.
/// Fakes only, no `simctl`.
@Suite("Simulator VoiceOver log reader", .timeLimit(.minutes(1)))
struct IOSSimulatorVoiceOverLogReaderTests {
    private static let time = Date(timeIntervalSince1970: 1_700_000_000)
    private static let speech = "SEND req:[0x1] OutputRequest:\nAction: 'Sound'\nAction: 'Heading'"
    /// The simulator's note has a pid and no `processName`.
    private static let announcement = "VoiceOver Received note: Announcement. Data:{\n    data = \"Saved, all of it\";\n    pid = 812;\n}"

    /// One `log stream --style ndjson` line.
    private static func ndjson(_ message: String, timestamp: String = "2023-11-14 22:13:20.000000+0000") -> String {
        let object: [String: Any] = [
            "eventMessage": message, "timestamp": timestamp, "processImagePath": "/x/VoiceOverTouch.app/vot",
            "messageType": "Debug",
        ]
        do {
            return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        } catch {
            Issue.record("Could not encode the fake log line: \(error)")
            return ""
        }
    }

    private final class FakeProcess: IOSSimulatorLogStream, Sendable {
        let lines: AsyncThrowingStream<String, any Error>
        private let continuation: AsyncThrowingStream<String, any Error>.Continuation
        private let stops = Mutex(0)
        var terminateCount: Int { stops.withLock { $0 } }

        init() {
            (lines, continuation) = AsyncThrowingStream.makeStream(of: String.self)
        }

        func push(_ line: String) { continuation.yield(line) }
        func end() { continuation.finish() }
        func stop() {
            stops.withLock { $0 += 1 }
            continuation.finish()
        }
    }

    private final class FakeLauncher: IOSSimulatorLogStreamLaunching, Sendable {
        private struct State {
            var commands: [SimulatorCommand] = []
            var processes: [FakeProcess] = []
        }

        private let state = Mutex(State())
        var commands: [SimulatorCommand] { state.withLock { $0.commands } }
        var processes: [FakeProcess] { state.withLock { $0.processes } }

        /// Prints `log stream`'s header as soon as it starts, like the real one once it streams.
        let printsHeader: Bool

        init(printsHeader: Bool = false) {
            self.printsHeader = printsHeader
        }

        func launch(_ command: SimulatorCommand) -> any IOSSimulatorLogStream {
            let process = FakeProcess()
            if printsHeader { process.push("Filtering the log data using \"process == \\\"vot\\\"\"") }
            state.withLock { state in
                state.commands.append(command)
                state.processes.append(process)
            }
            return process
        }
    }

    private func makeReader(_ launcher: FakeLauncher) -> IOSSimulatorVoiceOverLogReader {
        IOSSimulatorVoiceOverLogReader(
            deviceUDID: "SIM-UDID", xcrunPath: "/usr/bin/xcrun", launcher: launcher, readyWait: .milliseconds(20)
        )
    }

    /// The pump runs on another task: waits (bounded) for what the journal has to show.
    private func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
        for _ in 0..<400 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    @Test("the decoder reads eventMessage and timestamp, and skips the header and lines without a message")
    func decoder() {
        let decoder = IOSSimulatorVoiceOverLogDecoder()
        #expect(decoder.decode("Filtering the log data using \"process == \\\"vot\\\"\"") == nil)
        #expect(decoder.decode("{\"timestamp\":\"2023-11-14 22:13:20.000000+0000\"}") == nil)
        #expect(decoder.decode("{broken") == nil)
        let entry = decoder.decode(Self.ndjson("hello\nworld"))
        #expect(entry == VoiceOverLogEntry(message: "hello\nworld", time: Self.time))
        let withOffset = decoder.decode(Self.ndjson("x", timestamp: "2023-11-14 19:13:20.500000-0300"))
        #expect(withOffset?.time == Date(timeIntervalSince1970: 1_700_000_000.5))
    }

    @Test("start returns once log stream prints its header, so the first command's speech is not lost")
    func startWaitsForHeader() async throws {
        let launcher = FakeLauncher(printsHeader: true)
        let reader = IOSSimulatorVoiceOverLogReader(
            deviceUDID: "SIM-UDID", xcrunPath: "/usr/bin/xcrun", launcher: launcher, readyWait: .seconds(30)
        )
        let clock = ContinuousClock()
        let began = clock.now
        try await reader.start()
        #expect(clock.now - began < .seconds(5))
        await reader.close()
    }

    @Test("start spawns log stream on the simulator for the vot process, once")
    func startSpawnsLogStream() async throws {
        let launcher = FakeLauncher()
        let reader = makeReader(launcher)
        try await reader.start()
        try await reader.start()
        #expect(launcher.commands.count == 1)
        #expect(launcher.commands.first?.executable == "/usr/bin/xcrun")
        #expect(launcher.commands.first?.arguments == [
            "simctl", "spawn", "SIM-UDID", "log", "stream", "--level", "debug", "--style", "ndjson",
            "--predicate", "process == \"vot\"",
        ])
        await reader.close()
    }

    @Test("lines become phrases and an announcement without processName, in order, with full text")
    func feedsTheJournal() async throws {
        let launcher = FakeLauncher()
        let reader = makeReader(launcher)
        try await reader.start()
        let process = try #require(launcher.processes.first)
        process.push("Filtering the log data using \"process == \\\"vot\\\"\"")
        process.push(Self.ndjson(Self.announcement))
        process.push(Self.ndjson(Self.speech))
        let journal = reader.journal
        #expect(await eventually { await journal.speech(since: nil).phrases.count == 2 })
        let phrases = await journal.speech(since: nil).phrases
        #expect(phrases.map(\.text) == ["Sound", "Heading"])
        #expect(phrases.allSatisfy { $0.origin == .announcement && $0.request == 1 && $0.time == Self.time })
        let announcements = await journal.announcements(since: nil).items
        #expect(announcements == [
            .init(text: "Saved, all of it", time: Self.time, mark: 1, pid: 812, processName: nil),
        ])
        await reader.close()
    }

    @Test("a process that ended signals, and the next start spawns again keeping the marks")
    func endedThenReopen() async throws {
        let launcher = FakeLauncher()
        let reader = makeReader(launcher)
        try await reader.start()
        let journal = reader.journal
        var iterator = await journal.changes().makeAsyncIterator()
        launcher.processes[0].push(Self.ndjson(Self.speech))
        _ = await iterator.next()
        launcher.processes[0].end()
        _ = await iterator.next()

        try await reader.start()
        #expect(launcher.commands.count == 2)
        launcher.processes[1].push(Self.ndjson("SEND req:[0x1] OutputRequest:\nAction: 'More'"))
        #expect(await eventually { await journal.speech(since: nil).phrases.count == 3 })
        #expect(await journal.speech(since: nil).phrases.last?.mark == 3)
        await reader.close()
    }

    @Test("close ends the process and the journal's changes, and a later start fails")
    func closeEndsEverything() async throws {
        let launcher = FakeLauncher()
        let reader = makeReader(launcher)
        try await reader.start()
        var iterator = await reader.journal.changes().makeAsyncIterator()
        await reader.close()
        #expect(launcher.processes.first?.terminateCount == 1)
        #expect(await iterator.next() == nil)
        await #expect(throws: TrailError.self) { try await reader.start() }
        #expect(launcher.commands.count == 1)
    }

    @Test("twenty unrecognized lines make the format unknown: the process ends and start refuses")
    func formatUnknown() async throws {
        let launcher = FakeLauncher()
        let reader = makeReader(launcher)
        try await reader.start()
        let process = try #require(launcher.processes.first)
        for _ in 0..<20 { process.push(Self.ndjson("SEND req:[0x1] OutputRequest:")) }
        #expect(await eventually { process.terminateCount == 1 })
        await #expect(throws: TrailError.self) { try await reader.start() }
        #expect(launcher.commands.count == 1)
        await reader.close()
    }
}
