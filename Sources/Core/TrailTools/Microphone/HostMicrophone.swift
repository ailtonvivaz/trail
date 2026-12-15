import Foundation

/// The Mac's microphone, as a provider that plays it into a device uses it: its authorization
/// (read without asking), the request only an explicit choice of it may make, the Mac's inputs,
/// and a capture of headerless mono signed 16-bit PCM at 48 kHz from one of them.
public struct HostMicrophone: Sendable {
    /// Starts capturing `input` (nil: the Mac's default input) at once. `onPCM` runs in capture
    /// order; `onFailure` runs once if the capture stops on its own (the input was unplugged, the
    /// session was interrupted).
    public typealias Capture = @Sendable (
        _ input: String?,
        _ onFailure: @escaping @Sendable () -> Void,
        _ onPCM: @escaping @Sendable (Data) -> Void
    ) throws -> any HostMicrophoneRecording

    public let permission: @Sendable () -> String
    public let requestAccess: @Sendable () async throws -> Void
    /// The Mac's inputs as macOS names them. Reading them never asks for access.
    public let inputs: @Sendable () -> [MicrophoneInput]
    public let defaultInput: @Sendable () -> String?
    /// Signals each change of `inputs` or `defaultInput`.
    public let changes: @Sendable () -> AsyncStream<Void>
    public let capture: Capture

    public init(
        permission: @escaping @Sendable () -> String,
        requestAccess: @escaping @Sendable () async throws -> Void,
        inputs: @escaping @Sendable () -> [MicrophoneInput] = { [] },
        defaultInput: @escaping @Sendable () -> String? = { nil },
        changes: @escaping @Sendable () -> AsyncStream<Void> = { AsyncStream { $0.finish() } },
        capture: @escaping Capture
    ) {
        self.permission = permission
        self.requestAccess = requestAccess
        self.inputs = inputs
        self.defaultInput = defaultInput
        self.changes = changes
        self.capture = capture
    }
}

/// A running capture of the Mac's microphone.
public protocol HostMicrophoneRecording: Sendable {
    /// Releases the Mac's microphone. Idempotent.
    func stop()
}
