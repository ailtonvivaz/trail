import Foundation
import Synchronization
import Testing
import TrailIOSShared
@testable import TrailIOSDevice

/// The VoiceOver speech and cursor reader over the `vot` log stream. Fakes only.
@Suite("Physical device VoiceOver speech", .timeLimit(.minutes(1)))
struct IOSDeviceVoiceOverSpeechTests {
    private static let votPath = "/private/var/containers/Bundle/Application/ABC/VoiceOverTouch.app/vot"
    private static let speechLine = "SEND req:[0x7c6d113c60] OutputRequest:\nAction: 'Sound'\nAction: 'Heading'"
    private static let micros: Int64 = 1_700_000_000_000_000

    /// The device's log service: records the pid filter of every open and lets the test push events.
    private final class FakeLogs: IOSDeviceLogServices, Sendable {
        final class Channel: IOSDeviceChannel, Sendable {
            private let closes = Mutex(0)
            var closeCount: Int { closes.withLock { $0 } }
            func close() async throws { closes.withLock { $0 += 1 } }
        }

        private struct State {
            var pids: [UInt32?] = []
            var handlers: [@Sendable (IOSDeviceChannelEvent) -> Void] = []
            var channels: [Channel] = []
        }

        private let state = Mutex(State())

        var pids: [UInt32?] { state.withLock { $0.pids } }
        var channels: [Channel] { state.withLock { $0.channels } }

        func openLogStream(
            pid: UInt32?,
            events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
        ) async throws -> any IOSDeviceChannel {
            let channel = Channel()
            state.withLock { state in
                state.pids.append(pid)
                state.handlers.append(events)
                state.channels.append(channel)
            }
            return channel
        }

        func writeLogArchive(since: Date, sizeLimitBytes: UInt64, to destination: URL) async throws -> Int { 0 }

        /// What the generation's thread does: an element to the most recent stream.
        func push(_ messages: [String]) throws {
            let entries = messages.map {
                IOSDeviceLogEntry(
                    pid: 100, timestampMicros: IOSDeviceVoiceOverSpeechTests.micros, level: "info",
                    process: "vot", message: $0
                )
            }
            let data = try JSONEncoder().encode(IOSDeviceLogBatch(entries: entries))
            state.withLock { $0.handlers.last }?(.element(data))
        }

        func end() {
            state.withLock { $0.handlers.last }?(.ended(nil))
        }
    }

    private struct Rig {
        let speech: IOSDeviceVoiceOverSpeech
        let services: FakeIOSDeviceServices
        let logs: FakeLogs
    }

    private func makeRig(processes: [IOSDeviceProcess]) -> Rig {
        let services = FakeIOSDeviceServices(.init(processes: processes))
        let logs = FakeLogs()
        let speech = IOSDeviceVoiceOverSpeech(
            device: "test-device",
            services: { services },
            logs: { logs }
        )
        return Rig(speech: speech, services: services, logs: logs)
    }

    private static let vot = IOSDeviceProcess(pid: 4242, executable: votPath)

    /// The stream is consumed on another task: waits (bounded) for what the reader has to show.
    private func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
        for _ in 0..<400 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    @Test("start finds the vot process and opens the stream filtered by its pid")
    func startOpensFilteredStream() async throws {
        let rig = makeRig(processes: [
            IOSDeviceProcess(pid: 1, executable: "/sbin/launchd"),
            IOSDeviceProcess(pid: 77, executable: "/Applications/Other.app/vot"),
            Self.vot,
        ])
        try await rig.speech.start()
        try await rig.speech.start()
        #expect(rig.logs.pids == [4242])
        let empty = await rig.speech.speech(since: nil)
        #expect(empty.phrases.isEmpty)
        #expect(empty.next == 0)
        let cursor = await rig.speech.cursor()
        #expect(cursor == nil)
        await rig.speech.close()
        #expect(rig.logs.channels.first?.closeCount == 1)
    }

    @Test("two speech batches become phrases with increasing marks and one request per utterance")
    func speechBatches() async throws {
        let rig = makeRig(processes: [Self.vot])
        try await rig.speech.start()
        try rig.logs.push([Self.speechLine])
        #expect(await eventually { await rig.speech.speech(since: nil).phrases.count == 2 })
        try rig.logs.push(["SEND req:[0x7c6d113c60] OutputRequest:\nAction: 'Button, it's on'"])
        #expect(await eventually { await rig.speech.speech(since: nil).phrases.count == 3 })

        let all = await rig.speech.speech(since: nil)
        let time = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(all.phrases == [
            .init(text: "Sound", time: time, mark: 1, request: 1),
            .init(text: "Heading", time: time, mark: 2, request: 1),
            .init(text: "Button, it's on", time: time, mark: 3, request: 2),
        ])
        #expect(all.next == 3)
        await rig.speech.close()
    }

    @Test("a stream that ended signals, and the next start reopens it with a fresh pid")
    func endedThenReopen() async throws {
        let rig = makeRig(processes: [Self.vot])
        try await rig.speech.start()
        let changes = await rig.speech.changes()
        rig.logs.end()
        var iterator = changes.makeAsyncIterator()
        _ = await iterator.next()

        rig.services.update { $0.processes = [IOSDeviceProcess(pid: 9001, executable: Self.votPath)] }
        try await rig.speech.start()
        #expect(rig.logs.pids == [4242, 9001])

        try rig.logs.push([Self.speechLine])
        #expect(await eventually { await rig.speech.speech(since: nil).phrases.count == 2 })
        await rig.speech.close()
    }

    @Test("without a vot process start throws votNotRunning")
    func votNotRunning() async {
        let rig = makeRig(processes: [IOSDeviceProcess(pid: 1, executable: "/sbin/launchd")])
        await #expect(throws: IOSDeviceVoiceOverSpeechFailure(.votNotRunning)) {
            try await rig.speech.start()
        }
        #expect(rig.logs.pids.isEmpty)
        // VoiceOver turned on afterwards: the next start finds it.
        rig.services.update { $0.processes = [Self.vot] }
        do { try await rig.speech.start() } catch { Issue.record("start should open now: \(error)") }
        #expect(rig.logs.pids == [4242])
        await rig.speech.close()
    }

    @Test("a process list that fails is a streamFailed")
    func processListFails() async {
        let rig = makeRig(processes: [Self.vot])
        rig.services.update { $0.failure = .refused("no processes") }
        await #expect(throws: IOSDeviceVoiceOverSpeechFailure(.streamFailed("no processes"))) {
            try await rig.speech.start()
        }
    }

    @Test("twenty unrecognized lines before any recognized one make the format unknown")
    func formatUnknown() async throws {
        let rig = makeRig(processes: [Self.vot])
        try await rig.speech.start()
        try rig.logs.push(Array(repeating: "SEND req:[0x1] OutputRequest:", count: 20))
        let failed = await eventually {
            do { try await rig.speech.start() } catch { return true }
            return false
        }
        #expect(failed)
        await #expect(throws: IOSDeviceVoiceOverSpeechFailure(.formatUnknown)) { try await rig.speech.start() }
        #expect(await rig.speech.speech(since: nil).phrases.isEmpty)
        #expect(await rig.speech.cursor() == nil)
        #expect(rig.logs.channels.first?.closeCount == 1)
    }

    @Test("close finishes changes()")
    func closeFinishesChanges() async {
        let rig = makeRig(processes: [Self.vot])
        let changes = await rig.speech.changes()
        await rig.speech.close()
        var iterator = changes.makeAsyncIterator()
        #expect(await iterator.next() == nil)
    }
}
