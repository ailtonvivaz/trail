import Foundation
import TrailIOSDevice
import TrailRuntime
import TrailTools

/// The explicit export of the device's log archive: the device builds a `.logarchive` (33-36 s, ~320 MB
/// on a phone with days of log), and Trail unpacks it into a directory the caller names. It is the only place that
/// asks the device for the archive; a backfill never does.
extension IOSDeviceToolsProvider: LogArchiveExportToolProvider {
    public func exportLogArchive(
        _ request: LogArchiveExportRequest,
        for context: ToolSessionContext
    ) async throws -> LogArchiveExportPayload {
        try Task.checkCancellation()
        try requireIOSDevice(context)

        let clock = ContinuousClock()
        let started = clock.now
        let deviceID = context.deviceID
        let destination = URL(fileURLWithPath: request.destinationDirectory, isDirectory: true)
        let requestedAt = now()
        let since = request.lookbackSeconds.map { requestedAt.addingTimeInterval(-TimeInterval($0)) }
            ?? Date(timeIntervalSince1970: 0)

        let archive: URL
        do {
            try Self.createPrivateDirectories(at: destination)
            archive = try Self.availableArchiveURL(in: destination, deviceID: deviceID, at: requestedAt)
        } catch {
            throw Self.exportHostFailure(error, step: "destination", deviceID: deviceID)
        }

        let workDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-ios-device-log-export-\(UUID().uuidString)", isDirectory: true)
        do {
            try Self.createPrivateDirectories(at: workDirectory)
        } catch {
            throw Self.exportHostFailure(error, step: "work directory", deviceID: deviceID)
        }
        defer { Self.removeDirectory(workDirectory, what: "the device log export work directory") }

        let tar = workDirectory.appendingPathComponent("device-log-archive.tar")
        let sizeLimit = policy.logExportSizeLimitBytes
        let bytes = try await IOSDeviceToolCall.run(
            context,
            as: (any IOSDeviceLogsConnection).self,
            logsOperation: "log export"
        ) { connection in
            try await Self.exportArchive(
                connection: connection,
                since: since,
                destination: tar,
                sizeLimitBytes: sizeLimit
            )
        }
        try Task.checkCancellation()

        do {
            try await archiveReader.unpack(
                archiveTar: tar,
                into: archive,
                timeoutNanoseconds: policy.logExportCommandTimeoutNanoseconds
            )
            try Self.restrictPermissions(of: archive)
        } catch {
            // A half-unpacked archive is not an export: it must not stay where the caller will look.
            Self.removeDirectory(archive, what: "a partly unpacked device log archive")
            throw IOSDeviceLogsErrors.map(error, operation: "log export", deviceID: deviceID)
        }
        let elapsed = clock.now - started
        let milliseconds = Int(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
        return LogArchiveExportPayload(path: archive.path, bytes: bytes, durationMilliseconds: max(0, milliseconds))
    }

    /// `<directory>/device-<udid>-<UTC time>.logarchive`, numbered when that name is taken: an export never replaces
    /// an earlier one.
    static func availableArchiveURL(in directory: URL, deviceID: DeviceID, at date: Date) throws -> URL {
        let stamp = ISO8601DateFormatter().string(from: date).replacingOccurrences(of: ":", with: "-")
        let base = "device-\(deviceID.nativeIdentifier)-\(stamp)"
        for attempt in 0 ..< 100 {
            let name = attempt == 0 ? base : "\(base)-\(attempt + 1)"
            let candidate = directory.appendingPathComponent("\(name).logarchive", isDirectory: true)
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        throw TrailError(
            code: .invalidArgument,
            message: "The log archive destination already holds too many exports of this moment.",
            details: [.init(key: "field", value: "destinationDirectory")]
        )
    }

    /// Creates `directory` and any missing parent with mode 0700; a directory that already exists keeps its mode
    /// (the destination itself is the caller's choice).
    static func createPrivateDirectories(at directory: URL) throws {
        let fileManager = FileManager.default
        var missing: [URL] = []
        var current = directory.standardizedFileURL
        while !fileManager.fileExists(atPath: current.path) {
            missing.append(current)
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        for url in missing.reversed() {
            try fileManager.createDirectory(
                at: url,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
        }
    }

    /// Owner-only modes on the unpacked archive: 0700 for directories, 0600 for files (the device's logs are private
    /// to the user that exported them, whatever the tar recorded).
    static func restrictPermissions(of archive: URL) throws {
        let fileManager = FileManager.default
        func restrict(_ url: URL, isDirectory: Bool) throws {
            try fileManager.setAttributes([.posixPermissions: isDirectory ? 0o700 : 0o600], ofItemAtPath: url.path)
        }
        try restrict(archive, isDirectory: true)
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let entries = fileManager.enumerator(at: archive, includingPropertiesForKeys: keys) else { return }
        for case let url as URL in entries {
            let values = try url.resourceValues(forKeys: Set(keys))
            // A symbolic link is left alone: chmod would follow it out of the archive.
            if values.isSymbolicLink == true { continue }
            try restrict(url, isDirectory: values.isDirectory == true)
        }
    }

    private static func exportHostFailure(_ error: any Error, step: String, deviceID: DeviceID) -> TrailError {
        IOSDeviceToolsLog.logs.debug(
            "the device log export could not prepare its files",
            ["device": .id(deviceID.rawValue), "step": .private(step), "error.type": .type(of: error), "error": .error(error)]
        )
        if let error = error as? TrailError { return error }
        return TrailError(
            code: .hostTransportUnavailable,
            message: "Could not prepare the log archive export.",
            details: [.init(key: "step", value: step)]
        )
    }

    private static func removeDirectory(_ directory: URL, what: String) {
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            IOSDeviceToolsLog.logs.debug(
                "a device log directory was not removed",
                ["what": .private(what), "error.type": .type(of: error), "error": .error(error)]
            )
        }
    }
}
