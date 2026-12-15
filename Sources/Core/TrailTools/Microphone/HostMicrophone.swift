import Foundation

/// The Mac's microphone, as a provider that plays it into a device uses it: its authorization
/// (read without asking), the request only an explicit choice of it may make, and a capture of
/// headerless mono signed 16-bit PCM at 48 kHz.
public struct HostMicrophone: Sendable {
    /// Starts capturing at once. `onPCM` runs in capture order; `onFailure` runs once if the
    /// capture stops on its own (the input was unplugged, the session was interrupted).
    public typealias Capture = @Sendable (
        _ onFailure: @escaping @Sendable () -> Void,
        _ onPCM: @escaping @Sendable (Data) -> Void
    ) throws -> any HostMicrophoneRecording

    public let permission: @Sendable () -> String
    public let requestAccess: @Sendable () async throws -> Void
    public let capture: Capture

    public init(
        permission: @escaping @Sendable () -> String,
        requestAccess: @escaping @Sendable () async throws -> Void,
        capture: @escaping Capture
    ) {
        self.permission = permission
        self.requestAccess = requestAccess
        self.capture = capture
    }
}

/// A running capture of the Mac's microphone.
public protocol HostMicrophoneRecording: Sendable {
    /// Releases the Mac's microphone. Idempotent.
    func stop()
}
