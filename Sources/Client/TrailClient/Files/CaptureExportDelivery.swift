import Foundation
import TrailLogging
#if canImport(Darwin)
import Darwin
#endif

/// Delivers a copy. The daemon can return the same completed movie to several clients.
public enum CaptureExportDelivery {
    private static let logger = TrailLogger(.client, "capture-export")

    /// Check before rendering. Publication checks again after the daemon returns.
    public static func validate(
        destination: URL, options: CaptureExportOptions, overwrite: Bool = false
    ) throws {
        guard destination.isFileURL, !destination.hasDirectoryPath, !destination.path.contains("\0"),
              !["", ".", ".."].contains(destination.lastPathComponent) else {
            throw TrailClientError(code: .invalidArgument, message: "Choose an output file.")
        }
        try checkPackage(destination)
        try checkPackage(destination.deletingLastPathComponent().resolvingSymlinksInPath())
        let existing = try attributes(destination)
        if let existing, existing[.type] as? FileAttributeType != .typeRegular {
            throw TrailClientError(code: .invalidArgument, message: "Choose a regular file as the destination.")
        }
        let needsNewFile = options.compact == true || (options.mode ?? .original) != .original
        if needsNewFile && (overwrite || existing != nil) {
            throw TrailClientError(code: .invalidArgument, message: "Choose a new output path for edited or compact video.")
        }
        if !overwrite, existing != nil { throw occupied(destination) }
    }

    /// Never link the delivered file to the daemon's inode. Editing one copy must leave the other intact.
    @discardableResult
    public static func publish(
        _ export: CaptureExport, to destination: URL, options: CaptureExportOptions, overwrite: Bool = false
    ) throws -> CaptureExport {
        try validate(destination: destination, options: options, overwrite: overwrite)
        let source = URL(fileURLWithPath: export.path)
        guard let original = try attributes(source), original[.type] as? FileAttributeType == .typeRegular else {
            throw TrailClientError(code: .internal, message: "The exported file is unavailable.")
        }
        if let existing = try attributes(destination) {
            let samePath = source.resolvingSymlinksInPath().path == destination.resolvingSymlinksInPath().path
            let inode = original[.systemFileNumber] as? NSNumber
            let sameFile = inode != nil && inode == (existing[.systemFileNumber] as? NSNumber)
                && (existing[.systemNumber] as? NSNumber) == (original[.systemNumber] as? NSNumber)
            if samePath || sameFile {
                throw TrailClientError(code: .invalidArgument, message: "Choose a different file for the exported copy.")
            }
        }
        try copy(source, to: destination, overwrite: overwrite)
        return CaptureExport(
            captureID: export.captureID, kind: export.kind, path: destination.path,
            width: export.width, height: export.height, byteCount: export.byteCount, codec: export.codec,
            durationMilliseconds: export.durationMilliseconds, frames: export.frames, captions: export.captions,
            edits: export.edits, scenarioSteps: export.scenarioSteps, sourceByteCount: export.sourceByteCount,
            allocatedByteCount: export.allocatedByteCount == nil ? nil : allocatedBytes(at: destination),
            sourceDurationMilliseconds: export.sourceDurationMilliseconds, exportID: export.exportID
        )
    }

    private static func checkPackage(_ url: URL) throws {
        guard !url.pathComponents.contains(where: { $0.lowercased().hasSuffix(".trailcapture") }) else {
            throw TrailClientError(code: .invalidArgument, message: "Choose an output path outside the Capture package.")
        }
    }

    private static func attributes(_ file: URL) throws -> [FileAttributeKey: Any]? {
        do {
            return try FileManager.default.attributesOfItem(atPath: file.path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        } catch {
            logger.debug("Could not inspect an export path", ["error.type": .type(of: error)])
            throw TrailClientError(code: .internal, message: "The export path could not be checked.")
        }
    }

    private static func occupied(_ destination: URL) -> TrailClientError {
        TrailClientError(
            code: .invalidArgument, message: "The output file already exists. Choose another name.",
            details: [.init(key: "outputPath", value: destination.path)]
        )
    }

    private static func allocatedBytes(at file: URL) -> Int? {
        do {
            return try file.resourceValues(forKeys: [.fileAllocatedSizeKey]).fileAllocatedSize
        } catch {
            logger.debug("Exported copy allocation unavailable", ["error.type": .type(of: error)])
            return nil
        }
    }

    private static func copy(_ source: URL, to destination: URL, overwrite: Bool) throws {
        let failure = TrailClientError(
            code: .internal, message: "The export could not be copied to the output file.",
            details: [.init(key: "outputPath", value: destination.path)]
        )
        #if canImport(Darwin)
        // Pin the checked directory across the copy, including when the user selected it via a link.
        guard let resolved = realpath(destination.deletingLastPathComponent().path, nil) else { throw failure }
        defer { free(resolved) }
        guard let path = String(validatingCString: resolved) else { throw failure }
        try checkPackage(URL(fileURLWithPath: path, isDirectory: true))
        let folder = open(resolved, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard folder >= 0 else { throw failure }
        defer { close(folder) }
        let input = open(source.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard input >= 0 else { throw failure }
        defer { close(input) }
        var info = stat()
        guard fstat(input, &info) == 0, info.st_mode & Darwin.S_IFMT == Darwin.S_IFREG else { throw failure }

        let staged = ".\(UUID().uuidString).trail-partial"
        var cleanup = false
        defer {
            if cleanup, unlinkat(folder, staged, 0) != 0 {
                logger.debug("Could not remove partial export", ["errno": .public(errno)])
            }
        }
        // On APFS a clone initially shares blocks. Other volumes get a streaming copy.
        if fclonefileat(input, folder, staged, 0) != 0 {
            let output = openat(folder, staged, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard output >= 0 else { throw failure }
            cleanup = true
            let status = fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_DATA))
            guard close(output) == 0, status == 0 else { throw failure }
        }
        cleanup = true
        let name = destination.lastPathComponent
        if renameatx_np(folder, staged, folder, name, overwrite ? 0 : UInt32(RENAME_EXCL)) == 0 {
            cleanup = false
            return
        }
        if !overwrite, errno == ENOTSUP || errno == EINVAL {
            if linkat(folder, staged, folder, name, 0) == 0 { return }
        }
        if errno == EEXIST { throw occupied(destination) }
        throw failure
        #else
        do {
            let data = try Data(contentsOf: source, options: .mappedIfSafe)
            if overwrite {
                try data.write(to: destination, options: .atomic)
                return
            }
            let staged = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).trail-partial")
            try data.write(to: staged, options: .withoutOverwriting)
            defer {
                do { try FileManager.default.removeItem(at: staged) } catch {
                    logger.debug("Could not remove partial export", ["error.type": .type(of: error)])
                }
            }
            try FileManager.default.linkItem(at: staged, to: destination)
        } catch {
            logger.debug("Could not publish an export", ["error.type": .type(of: error)])
            if !overwrite, FileManager.default.fileExists(atPath: destination.path) { throw occupied(destination) }
            throw failure
        }
        #endif
    }
}
