import Foundation
import TrailHost

/// Where an app export lands: a folder on this Mac that exists (or is created) and holds none of
/// the files the export is about to write. An export never overwrites.
public enum ApplicationExportDestination {
    public static func prepare(directory: URL, files: [URL]) throws {
        guard directory.isFileURL else {
            throw TrailError(
                code: .invalidArgument,
                message: "The export destination must be a folder on \(TrailHostWording.thisHost).",
                details: [.init(key: "field", value: "destination")]
            )
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw TrailError(
                code: .invalidArgument,
                message: "The export destination folder could not be created.",
                details: [
                    .init(key: "field", value: "destination"),
                    .init(key: "cause", value: String(describing: error)),
                ]
            )
        }
        if let existing = files.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            throw TrailError(
                code: .invalidArgument,
                message: "The export destination already has a file with this name.",
                details: [
                    .init(key: "field", value: "destination"),
                    .init(key: "path", value: existing.path),
                ]
            )
        }
    }
}
