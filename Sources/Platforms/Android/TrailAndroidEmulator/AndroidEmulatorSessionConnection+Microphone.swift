import Foundation
import TrailAndroidShared
import TrailRuntime

extension AndroidEmulatorSessionConnection: AndroidMicrophoneConnection {
    /// The ready Runner's microphone. The channel outlives this admitted call on purpose: a source
    /// stays selected after the command that chose it, and the channel fails on its own once this
    /// Runner generation closes.
    func microphoneChannel() async throws -> any AndroidMicrophoneChannel {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        guard let runner = try runner(for: "microphone")
            as? any AndroidRunnerMicrophoneConnection & AndroidRunnerPushConnection
        else {
            throw runnerToolCapabilityUnavailable("microphone")
        }
        return AndroidRunnerMicrophoneChannel(runner: runner)
    }
}
