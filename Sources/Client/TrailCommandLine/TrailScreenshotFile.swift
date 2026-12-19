import Foundation
import TrailLogging
import TrailClient

enum TrailScreenshotFile {
    private static let logger = TrailLogger(.cli, "screenshot-file")

    static func write(_ data: Data, to destination: URL, overwrite: Bool) throws {
        if overwrite {
            try writeReplacing(data, to: destination)
        } else {
            try writeExclusively(data, to: destination)
        }
    }

    private static func writeReplacing(_ data: Data, to destination: URL) throws {
        do {
            try data.write(to: destination, options: [.atomic])
        } catch {
            throw writeFailure(destination: destination)
        }
    }

    /// Publishes a completely written inode with one exclusive hard-link operation. This keeps
    /// `--force` opt-in without exposing a partially written PNG or racing a preflight exists check.
    private static func writeExclusively(_ data: Data, to destination: URL) throws {
        let staging = destination.deletingLastPathComponent().appendingPathComponent(
            ".trail-screenshot-\(UUID().uuidString.lowercased()).tmp"
        )
        var stagingExists = false
        defer {
            if stagingExists {
                do {
                    try FileManager.default.removeItem(at: staging)
                } catch {
                    logger.debug(
                        "Could not remove screenshot staging file",
                        ["path": .private(staging.path), "error.type": .type(of: error), "error": .private(error)]
                    )
                }
            }
        }

        do {
            try data.write(to: staging, options: [.atomic])
            stagingExists = true
            try FileManager.default.linkItem(at: staging, to: destination)
            try FileManager.default.removeItem(at: staging)
            stagingExists = false
        } catch {
            if FileManager.default.fileExists(atPath: destination.path) {
                throw alreadyExists(destination)
            }
            throw writeFailure(destination: destination)
        }
    }

    static func alreadyExists(_ destination: URL) -> TrailClientError {
        TrailClientError(
            code: .invalidArgument,
            message: "The output file already exists. Pass --force to replace it.",
            details: [.init(key: "outputPath", value: destination.path)]
        )
    }

    private static func writeFailure(destination: URL) -> TrailClientError {
        TrailClientError(
            code: .internal,
            message: "The screenshot could not be written to the output path.",
            details: [.init(key: "outputPath", value: destination.path)],
            causes: [.internal]
        )
    }
}
