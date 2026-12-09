import Foundation
import TrailAndroidEmulatorControl
import TrailAndroidShared
import TrailRuntime


/// The Emulator's host frame over the Session's own gRPC connection (one per generation). An
/// Emulator Trail did not start has no connection (no token): nil, and the console bridge follows.
struct AndroidEmulatorSessionHostFrameCapture: AndroidHostFrameCapturing {
    let connection: @Sendable () throws -> AndroidEmulatorConnection

    func png(serial _: String, timeoutNanoseconds: UInt64) async throws -> Data? {
        let emulator: AndroidEmulatorConnection
        do {
            emulator = try connection()
        } catch let error as TrailError where error.code == .capabilityUnavailable {
            AndroidLog.screenshot.debug(
                "No emulator control connection for the host frame; the console bridge follows",
                ["error.code": .public(error.code)]
            )
            return nil
        }
        let frame = try await emulator.screenshot(
            format: .png,
            timeout: .nanoseconds(Int64(clamping: timeoutNanoseconds))
        )
        guard frame.format == .png, !frame.isEmpty else { return nil }
        return frame.pixels
    }
}
