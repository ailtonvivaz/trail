import Foundation
import TrailRuntime

/// A request to write the device's own log archive (`.logarchive`) to a directory of the host.
///
/// This is the explicit, slow path of device logs: the device builds the archive (tens of seconds, hundreds of MB), so
/// it is never part of a backfill. Only a physical iPhone has it; every other device answers `physical_unsupported`.
public struct LogArchiveExportRequest: Sendable, Hashable {
    public static let maximumDestinationBytes = 4_096

    /// How far back the archive reaches; nil exports everything the device keeps.
    public let lookbackSeconds: Int?
    /// An absolute directory of the host. It is created when it does not exist.
    public let destinationDirectory: String

    public init(lookbackSeconds: Int? = nil, destinationDirectory: String) throws {
        if let lookbackSeconds, lookbackSeconds < 1 {
            throw TrailError(
                code: .invalidArgument,
                message: "The log archive lookback must be at least one second.",
                details: [
                    .init(key: "field", value: "lookbackSeconds"),
                    .init(key: "minimum", value: "1"),
                ]
            )
        }
        guard destinationDirectory.hasPrefix("/"),
              destinationDirectory.lengthOfBytes(using: .utf8) <= Self.maximumDestinationBytes,
              !destinationDirectory.contains("\0")
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "The log archive destination must be an absolute directory path.",
                details: [.init(key: "field", value: "destinationDirectory")]
            )
        }
        self.lookbackSeconds = lookbackSeconds
        self.destinationDirectory = destinationDirectory
    }
}

/// What a provider reports of the archive it wrote.
public struct LogArchiveExportPayload: Sendable, Hashable {
    /// The `.logarchive` directory it wrote.
    public let path: String
    /// Bytes the device sent.
    public let bytes: Int
    public let durationMilliseconds: Int

    public init(path: String, bytes: Int, durationMilliseconds: Int) {
        self.path = path
        self.bytes = bytes
        self.durationMilliseconds = durationMilliseconds
    }
}

/// The archive an export wrote, bound to the Session generation that produced it.
public struct LogArchiveExportResult: Sendable, Hashable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let path: String
    public let bytes: Int
    public let durationMilliseconds: Int

    public init(
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        path: String,
        bytes: Int,
        durationMilliseconds: Int
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.path = path
        self.bytes = bytes
        self.durationMilliseconds = durationMilliseconds
    }
}

/// A Tool provider that can write its device's log archive. Separate from `LogsToolProvider` on purpose: it is not a
/// read and only the physical iPhone has it.
public protocol LogArchiveExportToolProvider: ToolProvider {
    func exportLogArchive(
        _ request: LogArchiveExportRequest,
        for context: ToolSessionContext
    ) async throws -> LogArchiveExportPayload
}

public extension TrailToolbox {
    /// Writes the device's log archive for this exact Session generation. A provider without the capability answers
    /// `capability_unavailable` with reason `physical_unsupported`.
    func exportLogArchive(
        _ request: LogArchiveExportRequest,
        using access: DeviceSessionAccess
    ) async throws -> LogArchiveExportResult {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let provider = try provider(for: context)
        guard let exporter = provider as? any LogArchiveExportToolProvider else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Exporting a log archive is not available on this device.",
                details: [
                    .init(key: "reason", value: PhysicalDeviceDiagnostic.physicalUnsupported.rawValue),
                    .init(key: "providerId", value: provider.providerID),
                    .init(key: "namespace", value: context.deviceID.namespace.rawValue),
                    .init(key: "capability", value: "logArchiveExport"),
                ]
            )
        }
        let payload = try await exporter.exportLogArchive(request, for: context)
        try Task.checkCancellation()
        guard !payload.path.isEmpty, payload.bytes >= 0, payload.durationMilliseconds >= 0 else {
            throw TrailError(
                code: .invalidArgument,
                message: "Log provider returned an invalid archive export.",
                details: [.init(key: "providerId", value: provider.providerID)]
            )
        }
        return LogArchiveExportResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            path: payload.path,
            bytes: payload.bytes,
            durationMilliseconds: payload.durationMilliseconds
        )
    }
}
