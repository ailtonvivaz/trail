import TrailRuntime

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

/// An open iOS Simulator, as the driver's state names it.
struct DaemonMicrophoneDriverSimulator: Sendable, Equatable {
    let deviceID: DeviceID
    let name: String
}

/// Trail Microphone and the open simulators its install or removal affects.
struct DaemonMicrophoneDriverReport: Sendable, Equatable {
    let status: DaemonMicrophoneDriverStatus
    /// Open iOS simulators: changing the driver restarts Core Audio and leaves each without sound.
    let openSimulators: [DaemonMicrophoneDriverSimulator]
    /// Open iOS simulators booted before Core Audio last restarted: no sound until they restart.
    let simulatorsWithoutSound: [DaemonMicrophoneDriverSimulator]
}

/// The host's Trail Microphone driver. Reading the status never prompts; install and remove
/// show the macOS administrator prompt and fail with a `TrailError`.
protocol DaemonMicrophoneDriverControlling: Sendable {
    func status() async -> DaemonMicrophoneDriverStatus
    func install() async throws -> DaemonMicrophoneDriverStatus
    func remove() async throws -> DaemonMicrophoneDriverStatus
    /// The booted simulators that started before Core Audio last restarted.
    func simulatorsWithoutSound(udids: Set<String>) -> Set<String>
}
