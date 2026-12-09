import TrailLogging
import Foundation
import TrailClient
import TrailMedia

/// The foldable's 3D model on a client that has no Xcode (Trail Remote): the Mac resolves it and
/// serves it in chunks (`resolveDeviceModel`); this keeps each model by its
/// sha256, so a device seen before draws without downloading again, and offline.
///
/// Files live under Application Support/`appFolder`/DeviceModels as `<sha256>.<format>` (`usdz`
/// for the iPhone Duo, `androidFoldArt` for an Android fold's packed art), excluded from backup, with an index of the last sha per device. The two most recent models are kept.
@MainActor
public final class DeviceModelLibrary {
    private let directory: URL
    private var index: [String: Entry]
    private var downloads: [String: Task<URL, any Error>] = [:]

    /// The most recent models kept; older ones are deleted.
    static let keptModels = 2

    private struct Entry: Codable, Hashable {
        let sha256: String
        var usedAt: Date
        /// Absent in an index written before Android folds were served: those were all `usdz`.
        var format: DeviceModelFormat?
    }

    public init(directory: URL) {
        self.directory = directory
        index = Self.readIndex(at: directory.appendingPathComponent(Self.indexName))
    }

    public static func persistent(appFolder: String) -> DeviceModelLibrary {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return DeviceModelLibrary(
            directory: base
                .appendingPathComponent(appFolder, isDirectory: true)
                .appendingPathComponent("DeviceModels", isDirectory: true)
        )
    }

    /// The model for `deviceID`: the Mac's current one (downloaded only when its sha is new), or,
    /// when the Mac cannot answer, the one kept from last time. Throws when there is neither.
    public func model(for deviceID: String, client: TrailClient) async throws -> URL {
        let descriptor: DeviceModelDescriptor
        do {
            descriptor = try await client.resolveDeviceModel(deviceID: deviceID)
        } catch {
            if let kept = keptModel(for: deviceID) {
                MirrorLog.stream.debug(
                    "Device model from cache; the Mac did not answer device=\(deviceID, privacy: .id) \(error: error)"
                )
                return kept
            }
            throw error
        }
        let url = try await file(for: descriptor, client: client)
        remember(descriptor.sha256, format: descriptor.format, for: deviceID)
        return url
    }

    /// The 3D mirror's model source (`FoldMirrorController`): the model the daemon serves for every
    /// fold (`FoldDeviceModel.servedFormat`), loaded from this library in the finish asked for. A
    /// failure (the Mac cannot provide one and none is kept) keeps the mirror 2D until retried.
    public func modelSource(client: TrailClient) -> FoldModelSource {
        { [self] model, deviceID, shell in
            let url = try await self.model(for: deviceID, client: client)
            return try await model.loadServed(from: url, shell: shell)
        }
    }

    /// The model kept for the device from an earlier answer, if its file is still here.
    public func keptModel(for deviceID: String) -> URL? {
        guard let entry = index[deviceID] else { return nil }
        let url = fileURL(sha256: entry.sha256, format: entry.format ?? .usdz)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// The most recently used model kept here, for a device the Mac cannot answer for now (a
    /// video of a foldable that is off): every foldable of a kind shares its model.
    public var latestModel: URL? {
        index.values.sorted { $0.usedAt > $1.usedAt }
            .map { fileURL(sha256: $0.sha256, format: $0.format ?? .usdz) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func file(for descriptor: DeviceModelDescriptor, client: TrailClient) async throws -> URL {
        let target = fileURL(sha256: descriptor.sha256, format: descriptor.format)
        if Self.size(of: target) == descriptor.byteCount { return target }
        // Two mirrors of the same device share one download.
        if let running = downloads[descriptor.sha256] { return try await running.value }
        let directory = directory
        let task = Task<URL, any Error> {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // The client verifies size and sha256 before handing the file over.
            let downloaded = try await client.downloadDeviceModel(descriptor, into: directory)
            if FileManager.default.fileExists(atPath: target.path) {
                try FileManager.default.removeItem(at: target)
            }
            try FileManager.default.moveItem(at: downloaded, to: target)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var excluded = target
            try excluded.setResourceValues(values)
            return target
        }
        downloads[descriptor.sha256] = task
        defer { downloads[descriptor.sha256] = nil }
        return try await task.value
    }

    private func remember(_ sha256: String, format: DeviceModelFormat, for deviceID: String) {
        index[deviceID] = Entry(sha256: sha256, usedAt: Date(), format: format)
        prune()
        writeIndex()
    }

    /// Keeps the most recently used models; a sha another device still names stays.
    private func prune() {
        let recent = Set(
            index.values.sorted { $0.usedAt > $1.usedAt }.map(\.sha256).reduce(into: [String]()) { kept, sha in
                if !kept.contains(sha), kept.count < Self.keptModels { kept.append(sha) }
            }
        )
        index = index.filter { recent.contains($0.value.sha256) }
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch {
            MirrorLog.stream.debug(
                "Device model cache not listed \(error: error)"
            )
            return
        }
        let extensions = Set(DeviceModelFormat.allCases.map(\.fileExtension))
        for file in files where extensions.contains(file.pathExtension) {
            guard !recent.contains(file.deletingPathExtension().lastPathComponent) else { continue }
            do {
                try FileManager.default.removeItem(at: file)
            } catch {
                MirrorLog.stream.debug(
                    "Old device model not removed file=\(file.lastPathComponent, privacy: .private) \(error: error)"
                )
            }
        }
    }

    private func writeIndex() {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(index).write(
                to: directory.appendingPathComponent(Self.indexName),
                options: .atomic
            )
        } catch {
            MirrorLog.stream.debug(
                "Device model index not written \(error: error)"
            )
        }
    }

    private static let indexName = "index.json"

    private static func readIndex(at url: URL) -> [String: Entry] {
        do {
            return try JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile {
            return [:]
        } catch {
            MirrorLog.stream.debug(
                "Device model index unreadable \(error: error)"
            )
            return [:]
        }
    }

    private func fileURL(sha256: String, format: DeviceModelFormat) -> URL {
        directory.appendingPathComponent("\(sha256).\(format.fileExtension)", isDirectory: false)
    }

    private static func size(of url: URL) -> Int? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            return (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue
        } catch {
            MirrorLog.stream.debug(
                "Device model size unreadable file=\(url.lastPathComponent, privacy: .private) \(error: error)"
            )
            return nil
        }
    }
}
