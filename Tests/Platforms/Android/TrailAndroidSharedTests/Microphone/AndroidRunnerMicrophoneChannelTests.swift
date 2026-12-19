import Foundation
import Synchronization
import Testing
import TrailRuntime

@testable import TrailAndroidShared

@Suite("Android Runner microphone channel")
struct AndroidRunnerMicrophoneChannelTests {
    @Test("A set sends the audio length, then the audio in ordered chunks")
    func setThenChunks() async throws {
        let runner = FakeMicrophoneRunner()
        let chunk = AndroidRunnerPrivateProtocol.maximumMicrophoneChunkBytes
        let pcm = Data((0 ..< chunk * 2 + 6).map { UInt8($0 % 256) })
        let result = try await AndroidRunnerMicrophoneChannel(runner: runner)
            .set(packageName: "com.example.app", pcm: pcm, loop: true)
        #expect(result == AndroidRunnerMicrophoneResult(active: true))
        #expect(runner.calls == [
            "set com.example.app \(pcm.count) loop", "audio 0 \(chunk)", "audio \(chunk) \(chunk)", "audio \(chunk * 2) 6",
        ])
        #expect(runner.received == pcm)
    }

    @Test("Silence sends no audio")
    func silence() async throws {
        let runner = FakeMicrophoneRunner()
        _ = try await AndroidRunnerMicrophoneChannel(runner: runner).set(packageName: "com.example.app", pcm: Data(), loop: false)
        #expect(runner.calls == ["set com.example.app 0 once"])
    }

    @Test("A refused set sends no audio and returns the reason")
    func refused() async throws {
        let runner = FakeMicrophoneRunner(setResult: .init(active: false, reason: "routing_refused"))
        let result = try await AndroidRunnerMicrophoneChannel(runner: runner)
            .set(packageName: "com.example.app", pcm: Data(count: 4), loop: false)
        #expect(result == AndroidRunnerMicrophoneResult(active: false, reason: "routing_refused"))
        #expect(runner.calls == ["set com.example.app 4 once"])
    }

    @Test("A chunk the Runner does not accept fails the set")
    func rejectedChunk() async {
        let runner = FakeMicrophoneRunner(acceptsAudio: false)
        await #expect(throws: TrailError.self) {
            _ = try await AndroidRunnerMicrophoneChannel(runner: runner)
                .set(packageName: "com.example.app", pcm: Data(count: 4), loop: false)
        }
    }

    @Test("Odd-length audio is refused before the Runner hears of it")
    func oddLength() async {
        let runner = FakeMicrophoneRunner()
        await #expect(throws: TrailError.self) {
            _ = try await AndroidRunnerMicrophoneChannel(runner: runner)
                .set(packageName: "com.example.app", pcm: Data(count: 3), loop: false)
        }
        #expect(runner.calls.isEmpty)
    }
}

private final class FakeMicrophoneRunner: AndroidRunnerMicrophoneConnection, AndroidRunnerPushConnection, Sendable {
    private struct State {
        var calls: [String] = []
        var received = Data()
    }

    private let state = Mutex(State())
    private let setResult: AndroidRunnerMicrophoneResult
    private let acceptsAudio: Bool

    init(setResult: AndroidRunnerMicrophoneResult = .init(active: true), acceptsAudio: Bool = true) {
        self.setResult = setResult
        self.acceptsAudio = acceptsAudio
    }

    var calls: [String] { state.withLock { $0.calls } }
    var received: Data { state.withLock { $0.received } }

    func setMicrophone(packageName: String, audioBytes: Int, loop: Bool) async throws -> AndroidRunnerMicrophoneResult {
        state.withLock { $0.calls.append("set \(packageName) \(audioBytes) \(loop ? "loop" : "once")") }
        return setResult
    }

    func appendMicrophoneAudio(offset: Int, chunk: Data) async throws -> Bool {
        state.withLock {
            $0.calls.append("audio \(offset) \(chunk.count)")
            $0.received.append(chunk)
        }
        return acceptsAudio
    }

    func setLiveMicrophone(packageName: String) async throws -> AndroidRunnerMicrophoneResult { .init(active: true) }

    func streamMicrophoneAudio(_ chunk: Data) async throws -> Bool { true }

    func clearMicrophone() async throws -> AndroidRunnerMicrophoneResult { .init(active: false) }

    func microphoneState() async throws -> AndroidRunnerMicrophoneState {
        .init(active: true, recording: false, recordings: 0)
    }

    func pushes(_ push: AndroidRunnerPush) async throws -> AsyncStream<Void> { AsyncStream { $0.finish() } }
}
