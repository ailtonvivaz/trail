import Foundation
import Synchronization
import TrailLogging

/// The client sessions this daemon started on one iPhone's media server and has not yet seen stopped.
///
/// A daemon killed with a stream open leaves its session running on the device for the session
/// timeout, holding the microphone. The marker survives the daemon, so the next open recognises such an
/// orphan as OURS and stops it; a stream whose client session is not in the marker belongs to someone
/// else (Device Hub, another Trail) and is never touched.
///
/// One file per UDID under the daemon data directory, one lowercase UUID per line. Without a directory
/// the marker lives in memory only (tests).
final class IOSDeviceMediaMarker: Sendable {
    private static let logger = TrailLogger(.ios, "device-media-marker")

    private let file: URL?
    private let memory = Mutex<Set<String>>([])
    /// Serializes the read-modify-write of the file.
    private let fileLock = Mutex<Void>(())

    init(directory: URL?, udid: String) {
        // A UDID is hex and dashes; anything else must not shape a path.
        let safe = String(udid.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "-" })
        file = directory.map { $0.appendingPathComponent("\(safe).media", isDirectory: false) }
    }

    /// The client session ids still marked, lowercase.
    func ids() -> Set<String> {
        guard file != nil else { return memory.withLock { $0 } }
        return fileLock.withLock { _ in readFile() }
    }

    private func readFile() -> Set<String> {
        guard let file else { return [] }
        do {
            let text = try String(contentsOf: file, encoding: .utf8)
            return Set(
                text.split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                    .filter { !$0.isEmpty }
            )
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        } catch {
            Self.logger.debug(
                "device media marker could not be read",
                ["error.type": .type(of: error), "error": .error(error)]
            )
            return []
        }
    }

    /// Marks `id` before its stream is asked for.
    func add(_ id: UUID) {
        update { $0.insert(id.uuidString.lowercased()) }
    }

    /// Strikes `id` once the device is known to run none of its streams.
    func remove(_ id: UUID) {
        update { $0.remove(id.uuidString.lowercased()) }
    }

    private func update(_ change: (inout Set<String>) -> Void) {
        guard let file else {
            memory.withLock { change(&$0) }
            return
        }
        fileLock.withLock { _ in
            var current = readFile()
            change(&current)
            do {
                if current.isEmpty {
                    if FileManager.default.fileExists(atPath: file.path) {
                        try FileManager.default.removeItem(at: file)
                    }
                    return
                }
                try FileManager.default.createDirectory(
                    at: file.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try (current.sorted().joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
            } catch {
                // The orphan would go unrecognised next time; it still dies by its device-side timeout.
                Self.logger.debug(
                    "device media marker could not be written",
                    ["error.type": .type(of: error), "error": .error(error)]
                )
            }
        }
    }
}
