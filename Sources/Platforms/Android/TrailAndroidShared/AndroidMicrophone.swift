import Foundation
import TrailRuntime

/// One Runner generation's virtual microphone. It ends with that Runner (a reboot, or a lock that
/// replaces it): its calls fail, its changes end, and the Runner has already unregistered its audio
/// policy, so the device records its own input again.
package protocol AndroidMicrophoneChannel: Sendable {
    /// Makes the Runner `packageName`'s microphone and sends `pcm` (headerless mono signed 16-bit
    /// PCM at 48 kHz; empty for silence).
    func set(packageName: String, pcm: Data, loop: Bool) async throws -> AndroidRunnerMicrophoneResult
    /// Makes the Runner play what `stream` brings, as it arrives.
    func setLive(packageName: String) async throws -> AndroidRunnerMicrophoneResult
    /// Live audio (headerless mono signed 16-bit PCM at 48 kHz) for a live set; false without one.
    func stream(_ chunk: Data) async throws -> Bool
    func clear() async throws -> AndroidRunnerMicrophoneResult
    func state() async throws -> AndroidRunnerMicrophoneState
    /// A signal each time a recording starts or stops on the device; it ends with this Runner generation.
    func changes() async throws -> AsyncStream<Void>
}

/// What the microphone provider needs from an Android Session: the ready Runner's microphone.
package protocol AndroidMicrophoneConnection: DeviceSessionConnection {
    func microphoneChannel() async throws -> any AndroidMicrophoneChannel
}

/// `AndroidMicrophoneChannel` over the Runner's private protocol.
package struct AndroidRunnerMicrophoneChannel: AndroidMicrophoneChannel {
    private let runner: any AndroidRunnerMicrophoneConnection & AndroidRunnerPushConnection

    package init(runner: any AndroidRunnerMicrophoneConnection & AndroidRunnerPushConnection) {
        self.runner = runner
    }

    package func set(packageName: String, pcm: Data, loop: Bool) async throws -> AndroidRunnerMicrophoneResult {
        guard pcm.count.isMultiple(of: 2), pcm.count <= AndroidRunnerPrivateProtocol.maximumMicrophoneAudioBytes else {
            throw TrailError(code: .invalidArgument, message: "Choose audio up to 10 minutes long.")
        }
        let result = try await runner.setMicrophone(packageName: packageName, audioBytes: pcm.count, loop: loop)
        guard result.active else { return result }
        var offset = 0
        while offset < pcm.count {
            try Task.checkCancellation()
            let end = min(offset + AndroidRunnerPrivateProtocol.maximumMicrophoneChunkBytes, pcm.count)
            let chunk = pcm.subdata(in: pcm.startIndex + offset ..< pcm.startIndex + end)
            guard try await runner.appendMicrophoneAudio(offset: offset, chunk: chunk) else {
                throw TrailError(
                    code: .protocolMismatch,
                    message: "The Android Runner did not accept the microphone audio.",
                    retryable: true
                )
            }
            offset = end
        }
        return result
    }

    package func setLive(packageName: String) async throws -> AndroidRunnerMicrophoneResult {
        try await runner.setLiveMicrophone(packageName: packageName)
    }

    package func stream(_ chunk: Data) async throws -> Bool {
        try await runner.streamMicrophoneAudio(chunk)
    }

    package func clear() async throws -> AndroidRunnerMicrophoneResult {
        try await runner.clearMicrophone()
    }

    package func state() async throws -> AndroidRunnerMicrophoneState {
        try await runner.microphoneState()
    }

    package func changes() async throws -> AsyncStream<Void> {
        try await runner.pushes(.microphoneChanged)
    }
}
