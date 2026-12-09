import Foundation
import TrailRuntime

/// The known physical devices on disk: `<data home>/devices/known-devices.json`, one document per
/// installation (the Debug build of each worktree has its own folder).
///
/// Same shape as the other daemon stores: an actor, each write atomic, keys sorted so the file
/// diffs cleanly. A file Trail cannot read is reported and treated as empty: the list then
/// refills from the next discovery and the file is written again, never a failed startup.
actor FileKnownDeviceStore: KnownDeviceStore {
    private struct Document: Codable {
        let devices: [KnownDevice]
    }

    private let fileURL: URL
    private let logger: TrailLogger

    init(
        dataDirectory: URL,
        logger: TrailLogger = TrailLogger(.daemon, "known-devices")
    ) {
        fileURL = dataDirectory
            .appendingPathComponent("devices", isDirectory: true)
            .appendingPathComponent("known-devices.json", isDirectory: false)
        self.logger = logger
    }

    var url: URL { fileURL }

    func load() -> [KnownDevice] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        do {
            return try JSONDecoder().decode(Document.self, from: Data(contentsOf: fileURL)).devices
        } catch {
            logger.notice(
                "Known devices could not be read; starting with none",
                [
                    "path": .private(fileURL.path),
                    "reason": .error(error),
                ]
            )
            return []
        }
    }

    func save(_ devices: [KnownDevice]) throws {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            // Device serials and names are personal data: 0600 file in a 0700 directory, like the other daemon state.
            try DaemonSecureFile.writeAtomically(encoder.encode(Document(devices: devices)), to: fileURL)
        } catch {
            throw TrailError(
                code: .internal,
                message: "Could not save the known devices.",
                details: [
                    .init(key: "path", value: fileURL.path),
                    .init(key: "cause", value: String(describing: error)),
                ]
            )
        }
    }
}
