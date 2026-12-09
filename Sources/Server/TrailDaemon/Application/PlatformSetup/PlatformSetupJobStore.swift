import Foundation
import TrailRuntime

/// Where the daemon keeps the last setup job of each platform: `platform-setup/jobs.json` under
/// its data folder. Each save is atomic.
///
/// A job found without an outcome was running when the daemon stopped: loading marks it
/// `interrupted` and writes that back, so the next start never sees a phantom live job.
actor PlatformSetupJobStore {
    private let fileURL: URL
    private let logger: TrailLogger
    private var cached: [PlatformSetupJobState]?

    init(
        dataDirectory: URL,
        logger: TrailLogger = TrailLogger(.daemon, "platform-setup-store")
    ) {
        fileURL = dataDirectory
            .appendingPathComponent("platform-setup", isDirectory: true)
            .appendingPathComponent("jobs.json", isDirectory: false)
        self.logger = logger
    }

    func load() -> [PlatformSetupJobState] {
        if let cached { return cached }
        var jobs = read()
        var changed = false
        for index in jobs.indices where jobs[index].outcome == nil {
            jobs[index].outcome = .interrupted
            jobs[index].bytesPerSecond = nil
            changed = true
        }
        cached = jobs
        if changed {
            do {
                try save(jobs)
            } catch {
                logger.warning(
                    "Interrupted setup jobs could not be written back",
                    ["reason": .error(error)]
                )
            }
        }
        return jobs
    }

    func save(_ jobs: [PlatformSetupJobState]) throws {
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(jobs).write(to: fileURL, options: .atomic)
            cached = jobs
        } catch {
            throw TrailError(
                code: .internal,
                message: "Could not save the platform setup jobs.",
                details: [
                    .init(key: "path", value: fileURL.path),
                    .init(key: "cause", value: String(describing: error)),
                ]
            )
        }
    }

    private func read() -> [PlatformSetupJobState] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode([PlatformSetupJobState].self, from: Data(contentsOf: fileURL))
        } catch {
            logger.warning(
                "Platform setup jobs could not be read; starting without them",
                ["path": .private(fileURL.path), "reason": .error(error)]
            )
            return []
        }
    }
}
