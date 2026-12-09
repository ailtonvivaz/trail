import Foundation
import TrailRuntime
import TrailTools

/// A group of tools a user can switch on or off; mirrors `TrailToolset` in TrailClient.
enum DaemonToolset: String, Codable, CaseIterable, Sendable {
    case basic
    case device
    case inspector
    case screenReader = "screen-reader"
    case locationCamera = "location-camera"
    case network
    case logs
    case capture
    case advanced
}

/// Which toolsets are enabled in this installation, one document for the Desktop, the CLI and the MCP.
/// `basic` is fixed: always enabled.
///
/// `unknown` holds ids this build does not know (written by a newer build sharing the data folder).
/// They are never enabled here, but they are kept and written back, so an older build's change does not
/// erase a newer build's toolset. On disk both live in the same `enabled` array of ids.
struct ToolsetSettings: Codable, Equatable, Sendable {
    var enabled: Set<DaemonToolset>
    var unknown: Set<String>

    init(enabled: Set<DaemonToolset>, unknown: Set<String> = []) {
        self.enabled = enabled
        self.unknown = unknown
    }

    static let `default` = ToolsetSettings(enabled: [.basic])

    private enum CodingKeys: String, CodingKey {
        case enabled
    }

    init(from decoder: any Decoder) throws {
        let ids = try decoder.container(keyedBy: CodingKeys.self).decode([String].self, forKey: .enabled)
        var known: Set<DaemonToolset> = []
        var other: Set<String> = []
        for id in ids {
            if let toolset = DaemonToolset(rawValue: id) { known.insert(toolset) } else { other.insert(id) }
        }
        self.init(enabled: known, unknown: other)
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(orderedIDs + unknown.sorted(), forKey: .enabled)
    }

    /// Enabled ids in `DaemonToolset.allCases` order.
    var orderedIDs: [String] {
        DaemonToolset.allCases.filter { enabled.contains($0) }.map(\.rawValue)
    }
}

/// Where the daemon keeps `ToolsetSettings`: `toolsets.json` in its data folder.
///
/// Same contract as `DaemonQuitSettingsStore`: the actor owns the read-modify-write, each change is
/// written atomically before the cached copy advances, then `changes()` wakes the `toolsets` topic.
/// A file Trail cannot read is logged and replaced by the defaults (only `basic`).
actor DaemonToolsetsStore {
    private let fileURL: URL
    private let logger: TrailLogger
    private let signal = ChangeSignal<Int>()
    private var cached: ToolsetSettings?

    init(
        dataDirectory: URL,
        logger: TrailLogger = TrailLogger(.daemon, "toolsets")
    ) {
        fileURL = dataDirectory.appendingPathComponent("toolsets.json", isDirectory: false)
        self.logger = logger
    }

    func settings() -> ToolsetSettings {
        if let cached { return cached }
        let loaded = load() ?? .default
        cached = loaded
        return loaded
    }

    /// Replaces the enabled set by the ids given, forcing `basic` in. An unknown id is refused.
    @discardableResult
    func replace(ids: [String]) throws -> ToolsetSettings {
        var enabled: Set<DaemonToolset> = [.basic]
        for id in ids {
            guard let toolset = DaemonToolset(rawValue: id) else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Unknown toolset '\(id)'.",
                    details: [
                        .init(key: "toolset", value: id),
                        .init(key: "known", value: DaemonToolset.allCases.map(\.rawValue).joined(separator: ", ")),
                    ]
                )
            }
            enabled.insert(toolset)
        }
        // Ids a newer build stored stay as they are: this PUT only speaks for the ids it knows.
        let updated = ToolsetSettings(enabled: enabled, unknown: settings().unknown)
        guard updated != settings() else { return updated }
        try persist(updated)
        logger.info("Toolsets changed", ["enabledCount": .public(updated.enabled.count)])
        signal.notifyAll()
        return updated
    }

    /// Yields after each change (latest-only per observer).
    nonisolated func changes() -> AsyncStream<Void> {
        signal.changes()
    }

    private func load() -> ToolsetSettings? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        do {
            var loaded = try JSONDecoder().decode(ToolsetSettings.self, from: Data(contentsOf: fileURL))
            loaded.enabled.insert(.basic)
            if !loaded.unknown.isEmpty {
                logger.debug(
                    "Toolsets file has ids this build does not know; kept, not enabled",
                    [
                        "unknownCount": .public(loaded.unknown.count),
                        "unknown": .private(loaded.unknown.sorted().joined(separator: ",")),
                    ]
                )
            }
            return loaded
        } catch {
            logger.warning(
                "Toolsets could not be read; using the defaults",
                [
                    "path": .private(fileURL.path),
                    "reason": .error(error),
                ]
            )
            return nil
        }
    }

    private func persist(_ settings: ToolsetSettings) throws {
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(settings).write(to: fileURL, options: .atomic)
            cached = settings
        } catch {
            throw TrailError(
                code: .internal,
                message: "Could not save the toolsets.",
                details: [
                    .init(key: "path", value: fileURL.path),
                    .init(key: "cause", value: String(describing: error)),
                ]
            )
        }
    }
}
