/// Whether Trail Microphone, the virtual input simulators use for file and speech sources,
/// is installed. The raw values are the wire strings.
enum DaemonMicrophoneDriverStatus: String, Sendable, Equatable {
    case installed
    case missing
    case outdated
    case notLoaded = "not_loaded"
}

enum DaemonMicrophoneDriverAction: Sendable, Equatable {
    case install
    case remove
}

/// The host's Trail Microphone driver. Reading the status never prompts; install and remove
/// show the macOS administrator prompt and fail with a `TrailError`.
protocol DaemonMicrophoneDriverControlling: Sendable {
    func status() async -> DaemonMicrophoneDriverStatus
    func install() async throws -> DaemonMicrophoneDriverStatus
    func remove() async throws -> DaemonMicrophoneDriverStatus
}
