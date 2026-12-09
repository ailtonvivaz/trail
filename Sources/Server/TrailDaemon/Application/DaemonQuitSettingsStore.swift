import Foundation
import TrailRuntime
import TrailTools

/// What happens to the devices Trail started when Trail quits completely.
enum QuitDevicesPolicy: String, Codable, CaseIterable, Sendable {
    case ask
    case shutDown
    case keepRunning
}

/// What quitting does, one document for the Desktop, the CLI and the MCP.
struct QuitSettings: Codable, Equatable, Sendable {
    /// True: Quit in Trail Desktop (⌘Q) closes only the Desktop and Trail stays in the menu bar.
    /// False: it quits Trail completely, like Quit Trail Completely in the menu bar.
    var keepInMenuBar: Bool
    var devicesOnQuit: QuitDevicesPolicy

    static let `default` = QuitSettings(keepInMenuBar: true, devicesOnQuit: .ask)
}

/// Where the daemon keeps `QuitSettings`: `quit-settings.json` in its data folder.
///
/// The actor owns the read-modify-write; each change is written atomically before the cached copy
/// advances, then `changes()` wakes the `quitSettings` topic. A file Trail cannot read is logged
/// and replaced by the defaults (keep in the menu bar, ask about devices).
actor DaemonQuitSettingsStore {
    private let fileURL: URL
    private let logger: TrailLogger
    private let signal = ChangeSignal<Int>()
    private var cached: QuitSettings?

    init(
        dataDirectory: URL,
        logger: TrailLogger = TrailLogger(.daemon, "quit-settings")
    ) {
        fileURL = dataDirectory.appendingPathComponent("quit-settings.json", isDirectory: false)
        self.logger = logger
    }

    func settings() -> QuitSettings {
        if let cached { return cached }
        let loaded = load() ?? .default
        cached = loaded
        return loaded
    }

    /// Changes the fields given; nil leaves a field as it is.
    @discardableResult
    func change(keepInMenuBar: Bool?, devicesOnQuit: QuitDevicesPolicy?) throws -> QuitSettings {
        guard keepInMenuBar != nil || devicesOnQuit != nil else {
            throw TrailError(
                code: .invalidArgument,
                message: "A quit settings change needs keepInMenuBar or devicesOnQuit."
            )
        }
        var updated = settings()
        if let keepInMenuBar { updated.keepInMenuBar = keepInMenuBar }
        if let devicesOnQuit { updated.devicesOnQuit = devicesOnQuit }
        guard updated != settings() else { return updated }
        try persist(updated)
        logger.info(
            "Quit settings changed",
            [
                "keepInMenuBar": .public(updated.keepInMenuBar),
                "devicesOnQuit": .public(updated.devicesOnQuit),
            ]
        )
        signal.notifyAll()
        return updated
    }

    /// Yields after each change (latest-only per observer).
    nonisolated func changes() -> AsyncStream<Void> {
        signal.changes()
    }

    private func load() -> QuitSettings? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        do {
            return try JSONDecoder().decode(QuitSettings.self, from: Data(contentsOf: fileURL))
        } catch {
            logger.warning(
                "Quit settings could not be read; using the defaults",
                [
                    "path": .private(fileURL.path),
                    "reason": .error(error),
                ]
            )
            return nil
        }
    }

    private func persist(_ settings: QuitSettings) throws {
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
                message: "Could not save the quit settings.",
                details: [
                    .init(key: "path", value: fileURL.path),
                    .init(key: "cause", value: String(describing: error)),
                ]
            )
        }
    }
}
