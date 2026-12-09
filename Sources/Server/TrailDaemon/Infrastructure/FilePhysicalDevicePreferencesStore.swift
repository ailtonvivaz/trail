import Foundation
import TrailRuntime

/// Daemon-wide settings of physical devices (not per device).
struct PhysicalDevicePreferences: Codable, Sendable, Hashable {
    /// Plugging a device turns its Wi-Fi on through the cable. Off by default.
    var turnOnWirelessWhenPlugged: Bool = false
    /// The user asked for something that needs Local Network (a Wi-Fi gesture) at least once: the Bonjour
    /// browse and the adb server's mDNS may run (`LocalNetworkIntent`). Not on the wire: no client sets it.
    var localNetworkIntent: Bool = false

    init(turnOnWirelessWhenPlugged: Bool = false, localNetworkIntent: Bool = false) {
        self.turnOnWirelessWhenPlugged = turnOnWirelessWhenPlugged
        self.localNetworkIntent = localNetworkIntent
    }

    /// A file written before `localNetworkIntent` existed has no such key.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        turnOnWirelessWhenPlugged = try container.decodeIfPresent(Bool.self, forKey: .turnOnWirelessWhenPlugged) ?? false
        localNetworkIntent = try container.decodeIfPresent(Bool.self, forKey: .localNetworkIntent) ?? false
    }
}

protocol PhysicalDevicePreferencesStoring: Sendable {
    func load() async -> PhysicalDevicePreferences
    func save(_ preferences: PhysicalDevicePreferences) async throws
}

/// `<data home>/devices/preferences.json`, one document per installation. Same shape as
/// `FileKnownDeviceStore`: an actor, atomic writes, sorted keys. A missing file is the defaults; a
/// file Trail cannot read is reported and treated as the defaults (off), never a failed startup.
actor FilePhysicalDevicePreferencesStore: PhysicalDevicePreferencesStoring {
    private let fileURL: URL
    private let logger: TrailLogger

    init(
        dataDirectory: URL,
        logger: TrailLogger = TrailLogger(.daemon, "physical-device-preferences")
    ) {
        fileURL = dataDirectory
            .appendingPathComponent("devices", isDirectory: true)
            .appendingPathComponent("preferences.json", isDirectory: false)
        self.logger = logger
    }

    var url: URL { fileURL }

    func load() -> PhysicalDevicePreferences {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return PhysicalDevicePreferences() }
        do {
            return try JSONDecoder().decode(PhysicalDevicePreferences.self, from: Data(contentsOf: fileURL))
        } catch {
            logger.notice(
                "Physical device preferences could not be read; using the defaults",
                [
                    "path": .private(fileURL.path),
                    "reason": .error(error),
                ]
            )
            return PhysicalDevicePreferences()
        }
    }

    func save(_ preferences: PhysicalDevicePreferences) throws {
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(preferences).write(to: fileURL, options: .atomic)
        } catch {
            throw TrailError(
                code: .internal,
                message: "Could not save the physical device preferences.",
                details: [
                    .init(key: "path", value: fileURL.path),
                    .init(key: "cause", value: String(describing: error)),
                ]
            )
        }
    }
}
