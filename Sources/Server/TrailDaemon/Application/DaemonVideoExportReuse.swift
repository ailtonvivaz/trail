#if canImport(TrailMedia)
import Darwin
import Foundation

/// Recent completed renders in this daemon's own gallery. The files belong to the
/// capture store. Dropping a reference here never removes a delivered movie.
struct DaemonVideoExportReuse: Sendable {
    struct Request: Hashable, Sendable {
        fileprivate let captureID: String
        fileprivate let options: DaemonCaptureExportOptions
        fileprivate let inputs: [URL: FileVersion]

        fileprivate var isCurrent: Bool {
            inputs.allSatisfy { FileVersion($0.key) == $0.value }
        }
    }

    /// Compare both file identity and changes in place. A rename over the old path
    /// can preserve length and modification time. A rewrite can preserve the inode.
    fileprivate struct FileVersion: Hashable, Sendable {
        let volume: dev_t
        let inode: ino_t
        let bytes: off_t
        let modified: time_t
        let modifiedNanoseconds: Int
        let changed: time_t
        let changedNanoseconds: Int

        init?(_ url: URL) {
            var info = stat()
            guard url.isFileURL, lstat(url.deletingLastPathComponent().path, &info) == 0,
                  info.st_mode & Darwin.S_IFMT == Darwin.S_IFDIR,
                  lstat(url.path, &info) == 0,
                  info.st_mode & Darwin.S_IFMT == Darwin.S_IFREG, info.st_size >= 0 else { return nil }
            volume = info.st_dev
            inode = info.st_ino
            bytes = info.st_size
            modified = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changed = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    private struct Entry: Sendable {
        let request: Request
        let result: DaemonCaptureExport
        let output: FileVersion
    }

    private var recent: [Entry] = []

    static func request(
        for status: DaemonCaptureStatus, options: DaemonCaptureExportOptions, store: DaemonCaptureStore
    ) -> Request? {
        let manifest = status.manifest
        guard options.compact || options.mode != .original,
              status.phase == .ready, manifest.kind == .video, let video = manifest.video,
              video.endedAt != nil, video.durationNanoseconds != nil,
              !manifest.device.foldable, Set(video.segments.map(\.panel)).count == 1,
              status.directory.standardizedFileURL == store.folder(manifest.id).standardizedFileURL
        else { return nil }

        var files = [DaemonCaptureFormat.manifestFilename, video.timeline] + video.mediaFiles
        if let frame = manifest.frame { files += frame.layers.map(\.file) }
        var inputs: [URL: FileVersion] = [:]
        for file in files {
            let url = status.directory.appendingPathComponent(file)
            guard let version = FileVersion(url) else { return nil }
            inputs[url] = version
        }
        return Request(captureID: manifest.id, options: options, inputs: inputs)
    }

    mutating func existing(_ request: Request) -> DaemonCaptureExport? {
        guard let index = recent.firstIndex(where: { $0.request == request }) else { return nil }
        let entry = recent.remove(at: index)
        guard FileVersion(entry.result.file) == entry.output, request.isCurrent else { return nil }
        recent.append(entry)
        return entry.result
    }

    mutating func remember(_ result: DaemonCaptureExport, for request: Request) {
        // The input files may have changed while the writer was running.
        guard result.captureID == request.captureID, result.kind == .video, result.byteCount > 0,
              let output = FileVersion(result.file), output.bytes == result.byteCount,
              request.isCurrent else { return }
        recent.removeAll { $0.request == request }
        if recent.count >= 8 { recent.removeFirst() }
        recent.append(Entry(request: request, result: result, output: output))
    }

    mutating func forget(_ captureID: String) {
        recent.removeAll { $0.request.captureID == captureID }
    }
}
#endif
