import Foundation
import TrailRuntime

/// Where Trail remembers how it should run Simulators: one document, read and written the same
/// way by the CLI, the MCP and the Desktop.
///
/// The actor owns the whole read-modify-write, and each change is written atomically before the
/// in-memory copy advances, so two surfaces changing a profile at once cannot lose one another's
/// edit. A document Trail cannot read is reported and replaced by the defaults rather than
/// failing a boot: the worst case of this feature is a stock Simulator, never a broken one.
actor DaemonSimulatorProfileStore: SimulatorProfileConfiguring {
    private struct Document: Codable, Sendable {
        let schemaVersion: UInt16
        let config: SimulatorProfileConfig
    }

    private static let currentSchemaVersion: UInt16 = 1

    private let fileURL: URL
    private let logger: TrailLogger
    private let now: @Sendable () -> Date
    private var cached: SimulatorProfileConfig?

    init(
        dataDirectory: URL,
        seed: SimulatorProfileConfig = .default,
        logger: TrailLogger = TrailLogger(.daemon, "simulator-profile"),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        fileURL = dataDirectory.appendingPathComponent("simulator-profile.json", isDirectory: false)
        self.logger = logger
        self.now = now
        self.seed = seed
    }

    private let seed: SimulatorProfileConfig

    var url: URL { fileURL }

    // MARK: - Reading

    func configuration() async -> SimulatorProfileConfig {
        if let cached { return cached }
        let loaded = load() ?? seed
        cached = loaded
        return loaded
    }

    func settings(forDevice udid: String) async -> SimulatorProfileSettings {
        await configuration().settings(forDevice: udid)
    }

    func notices(forDevice udid: String) async -> [SimulatorFeatureNotice] {
        await configuration().devices[udid]?.notices ?? []
    }

    // MARK: - Writing

    @discardableResult
    func setFeature(
        _ feature: SimulatorFeatureID,
        enabled: Bool,
        reason: String,
        forDevice udid: String
    ) async throws -> SimulatorProfileSettings {
        var config = await configuration()
        var device = config.devices[udid] ?? SimulatorProfileDeviceConfig()

        if enabled {
            device.enabledFeatures.insert(feature)
            device.disabledFeatures.remove(feature)
            device.enablementReasons.removeAll { $0.feature == feature }
            device.enablementReasons.append(
                SimulatorFeatureEnablement(feature: feature, reason: reason, decidedAt: now())
            )
            // The question has been answered; the offer goes away.
            device.notices.removeAll { $0.feature == feature }
        } else {
            device.enabledFeatures.remove(feature)
            device.disabledFeatures.insert(feature)
            device.enablementReasons.removeAll { $0.feature == feature }
        }

        config.devices[udid] = device
        try persist(config)
        return config.settings(forDevice: udid)
    }

    @discardableResult
    func setSlim(enabled: Bool, forDevice udid: String?) async throws -> SimulatorProfileConfig {
        var config = await configuration()
        if let udid {
            var device = config.devices[udid] ?? SimulatorProfileDeviceConfig()
            device.isSlimEnabled = enabled
            config.devices[udid] = device
        } else {
            config.isSlimEnabled = enabled
        }
        try persist(config)
        return config
    }

    @discardableResult
    func setDeviceFeatures(
        slim: Bool,
        enabled: Set<SimulatorFeatureID>,
        reason: String,
        forDevice udid: String
    ) async throws -> SimulatorProfileSettings {
        var config = await configuration()
        var device = config.devices[udid] ?? SimulatorProfileDeviceConfig()
        device.isSlimEnabled = slim
        device.enabledFeatures = enabled
        // Whatever the global choice turns on, this device's answer is the whole answer.
        device.disabledFeatures = config.enabledFeatures.subtracting(enabled)
        let decidedAt = now()
        device.enablementReasons = enabled.sorted().map {
            SimulatorFeatureEnablement(feature: $0, reason: reason, decidedAt: decidedAt)
        }
        device.notices.removeAll { enabled.contains($0.feature) }
        config.devices[udid] = device
        try persist(config)
        return config.settings(forDevice: udid)
    }

    @discardableResult
    func resetDevice(_ udid: String) async throws -> SimulatorProfileSettings {
        var config = await configuration()
        config.devices.removeValue(forKey: udid)
        try persist(config)
        return config.settings(forDevice: udid)
    }

    func raiseNotice(_ notice: SimulatorFeatureNotice, forDevice udid: String) async throws {
        var config = await configuration()
        var device = config.devices[udid] ?? SimulatorProfileDeviceConfig()
        // A feature already on needs no offer, and the same offer twice is noise.
        guard !device.enabledFeatures.contains(notice.feature),
              !device.notices.contains(where: { $0.feature == notice.feature })
        else {
            return
        }
        device.notices.append(notice)
        config.devices[udid] = device
        try persist(config)
    }

    func clearNotice(feature: SimulatorFeatureID, forDevice udid: String) async throws {
        var config = await configuration()
        guard var device = config.devices[udid],
              device.notices.contains(where: { $0.feature == feature })
        else {
            return
        }
        device.notices.removeAll { $0.feature == feature }
        config.devices[udid] = device.isEmpty ? nil : device
        try persist(config)
    }

    // MARK: - Disk

    private func load() -> SimulatorProfileConfig? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(Document.self, from: Data(contentsOf: fileURL)).config
        } catch {
            logger.warning(
                "Simulator profile config could not be read; using the defaults",
                [
                    "path": .private(fileURL.path),
                    "reason": .error(error),
                ]
            )
            return nil
        }
    }

    private func persist(_ config: SimulatorProfileConfig) throws {
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let document = Document(schemaVersion: Self.currentSchemaVersion, config: config)
            try encoder.encode(document).write(to: fileURL, options: .atomic)
            cached = config
        } catch {
            throw TrailError(
                code: .internal,
                message: "Could not save the Simulator profile configuration.",
                details: [
                    .init(key: "path", value: fileURL.path),
                    .init(key: "cause", value: String(describing: error)),
                ]
            )
        }
    }
}
