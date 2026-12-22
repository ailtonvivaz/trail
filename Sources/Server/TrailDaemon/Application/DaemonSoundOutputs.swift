import Foundation
import TrailAndroidEmulatorTools
import TrailMicrophoneAudio
import TrailRuntime
import TrailTools

/// `sound-outputs.json` in the daemon's data folder: each device's chosen output and the route Trail put on it.
struct DaemonSoundOutputStore: SoundOutputStore {
    private static let maximumBytes = 1_024 * 1_024
    private let file: URL

    init(dataDirectory: URL) {
        file = dataDirectory.appendingPathComponent("sound-outputs.json", isDirectory: false)
    }

    func load() throws -> [String: SavedSoundOutput] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        return try JSONDecoder().decode(
            [String: SavedSoundOutput].self,
            from: DaemonSecureFile.readUserOnly(file, maximumByteCount: Self.maximumBytes)
        )
    }

    func save(_ outputs: [String: SavedSoundOutput]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try DaemonSecureFile.prepareDirectory(file.deletingLastPathComponent())
        try DaemonSecureFile.writeAtomically(encoder.encode(outputs), to: file)
    }
}

/// One sound output provider per device namespace. A namespace without one plays as it always did.
struct SoundOutputProviders: SoundOutputProvider {
    let providers: [DeviceNamespace: any SoundOutputProvider]

    func support(for deviceID: DeviceID) async -> SoundOutputSupport {
        await providers[deviceID.namespace]?.support(for: deviceID) ?? SoundOutputSupport(unsupported: .unavailable)
    }

    func apply(
        _ destination: SoundOutputDestination, route: SoundOutputRoute?, deviceID: DeviceID
    ) async throws -> SoundOutputRoute? {
        try await providers[deviceID.namespace]?.apply(destination, route: route, deviceID: deviceID)
    }

    func activity(deviceID: DeviceID) -> AsyncStream<SoundOutputActivity> {
        providers[deviceID.namespace]?.activity(deviceID: deviceID) ?? AsyncStream { $0.finish() }
    }

    func stopped(deviceID: DeviceID) async {
        await providers[deviceID.namespace]?.stopped(deviceID: deviceID)
    }
}

/// How the daemon reaches the Mac's outputs; the default changes nothing.
struct DaemonSoundOutputs: Sendable {
    var provider: any SoundOutputProvider = SoundOutputProviders(providers: [:])
    var host = HostSoundOutputs()
}

#if os(macOS)
extension HostSoundPlayer: SoundPlaying {}
#endif

extension SoundOutputRequester {
    /// Who is behind a client. A person uses the apps, or types commands in a terminal, whose session the
    /// CLI then gives as its instance; under an agent it gives the agent's.
    init(clientKind: SessionClientKind, clientInstanceID: String) {
        self = switch clientKind {
        case .mcp: .agent
        case .cli: clientInstanceID.hasPrefix("cli-term-") ? .person : .agent
        case .desktop, .remote, .test, .unknown, .daemon: .person
        }
    }
}

extension DeviceControlHolder {
    /// The agent whose use silences the device; nil for a person, who wants to hear it.
    var soundAgent: String? {
        SoundOutputRequester(clientKind: clientKind, clientInstanceID: clientInstanceID) == .agent ? clientInstanceID : nil
    }
}
