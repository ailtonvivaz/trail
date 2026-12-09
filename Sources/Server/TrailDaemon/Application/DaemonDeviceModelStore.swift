import Crypto
import Foundation
import TrailLogging
import TrailRuntime

/// What a device model shows. `foldable3d` is a multi-panel device with a real hinge.
enum DaemonDeviceModelKind: String, Sendable, Hashable {
    case foldable3d
}

enum DaemonDeviceModelFormat: String, Sendable, Hashable {
    case usdz
    case androidFoldArt
}

/// A model file the host can provide for one device. `url` is absolute and never leaves the
/// daemon: clients only see `sourceDescription` (toolchain build and a path relative to the
/// toolchain) and the content digest.
struct DaemonDeviceModelFile: Sendable, Hashable {
    let url: URL
    let kind: DaemonDeviceModelKind
    let format: DaemonDeviceModelFormat
    /// Where the host found the model, without any absolute host path.
    let sourceDescription: String
    /// The finishes the model carries (for example Dark and Light).
    let variants: [String]
}

/// Finds the model file for a device the Runtime reports as foldable. Which toolchain carries
/// which model is host knowledge and stays behind this seam; the store only asks the device's
/// own fold capability whether it has a hinge.
protocol DaemonDeviceModelSource: Sendable {
    /// `hardwareModel`: the device's (`DeviceDescriptor.hardwareModel`), nil when the catalog
    /// does not list it.
    func modelFile(
        for deviceID: DeviceID,
        hardwareModel: String?,
        fold: DeviceFoldState
    ) async -> DaemonDeviceModelFile?
}

/// The descriptor exposed to the wire layer. The model bytes are read in bounded chunks through
/// `DaemonDeviceModelStore.readChunk`, never embedded here.
struct DaemonDeviceModelResolution: Sendable, Hashable {
    let deviceID: DeviceID
    let kind: DaemonDeviceModelKind
    let format: DaemonDeviceModelFormat
    let sha256: String
    let byteCount: Int
    let sourceRevision: String
    let variants: [String]
}

struct DaemonDeviceModelChunk: Sendable, Hashable {
    let deviceID: DeviceID
    let sha256: String
    /// Size of the whole model file.
    let byteCount: Int
    let offset: Int
    let data: Data
}

/// Resolves the 3D model of a foldable device and serves it content-addressed.
///
/// The digest is computed once per file identity (path, inode, size, modification time) and kept
/// in memory. A chunk is read only from the file this store resolved for that device and digest;
/// the file identity is checked before and after every read, so a model that changed under the
/// daemon (Xcode updated or switched) fails `observation_stale` (`reason=asset_changed`) instead
/// of serving bytes that do not match the digest.
actor DaemonDeviceModelStore {
    static let maximumModelBytes = 64 * 1_024 * 1_024
    static let maximumChunkBytes = 4 * 1_024 * 1_024
    static let maximumSourceRevisionBytes = 256

    private static let logger = TrailLogger(.daemon, "device-model")
    private static let hashReadBytes = 1_024 * 1_024

    struct FileIdentity: Sendable, Hashable {
        let path: String
        let fileNumber: UInt64
        let size: Int
        let modifiedAt: TimeInterval
    }

    private struct Resolved: Sendable {
        let file: DaemonDeviceModelFile
        let identity: FileIdentity
        let resolution: DaemonDeviceModelResolution
    }

    private let source: any DaemonDeviceModelSource
    private var digests: [FileIdentity: String] = [:]
    private var digestTasks: [FileIdentity: Task<String, any Error>] = [:]
    private var resolvedByDevice: [DeviceID: Resolved] = [:]

    init(source: any DaemonDeviceModelSource) {
        self.source = source
    }

    /// Runs inside a finite Session: the device's own fold capability says whether it has a hinge.
    func resolve(
        using access: DeviceSessionAccess,
        hardwareModel: String?
    ) async throws -> DaemonDeviceModelResolution {
        let deviceID = access.deviceID
        let fold: DeviceFoldState
        do {
            fold = try await access.foldState().state
        } catch let error as TrailError where error.code == .capabilityUnavailable {
            Self.logger.debug(
                "Device has no fold capability; no 3D model",
                [
                    "deviceId": .id(deviceID.rawValue),
                    "cause": .private(error.message),
                ]
            )
            throw Self.unavailable(reason: "device_not_foldable", deviceID: deviceID)
        }
        guard let file = await source.modelFile(for: deviceID, hardwareModel: hardwareModel, fold: fold) else {
            Self.logger.debug(
                "No host model for foldable device",
                [
                    "deviceId": .id(deviceID.rawValue),
                    "panelCount": .public(fold.panelCount),
                ]
            )
            throw Self.unavailable(reason: "model_unavailable", deviceID: deviceID)
        }
        return try await resolve(file: file, deviceID: deviceID)
    }

    /// One bounded chunk of the model resolved for `deviceID` and `sha256`. Never opens a Session
    /// and never reads a file this store did not resolve.
    func readChunk(
        deviceID: DeviceID,
        sha256: String,
        offset: Int,
        length: Int
    ) throws -> DaemonDeviceModelChunk {
        guard Self.isDigest(sha256),
              offset >= 0,
              (1 ... Self.maximumChunkBytes).contains(length)
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "The device model chunk request is invalid."
            )
        }
        guard let resolved = resolvedByDevice[deviceID], resolved.resolution.sha256 == sha256 else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The requested device model was not resolved by this daemon; resolve it again.",
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "reason", value: "model_unavailable"),
                ]
            )
        }
        let byteCount = resolved.identity.size
        guard offset < byteCount else {
            throw TrailError(
                code: .invalidArgument,
                message: "The device model chunk starts past the end of the model.",
                details: [
                    .init(key: "offset", value: String(offset)),
                    .init(key: "byteCount", value: String(byteCount)),
                ]
            )
        }
        let count = min(length, byteCount - offset)
        try requireUnchanged(resolved, deviceID: deviceID)
        let data: Data
        do {
            let handle = try FileHandle(forReadingFrom: resolved.file.url)
            defer {
                do {
                    try handle.close()
                } catch {
                    Self.logger.debug(
                        "Closing the device model file failed",
                        ["cause": .error(error)]
                    )
                }
            }
            try handle.seek(toOffset: UInt64(offset))
            data = try handle.read(upToCount: count) ?? Data()
        } catch {
            Self.logger.debug(
                "Reading the device model file failed",
                [
                    "deviceId": .id(deviceID.rawValue),
                    "cause": .error(error),
                ]
            )
            resolvedByDevice[deviceID] = nil
            throw Self.changed(deviceID: deviceID)
        }
        // The identity read after the bytes proves they came from the file the digest describes.
        try requireUnchanged(resolved, deviceID: deviceID)
        guard data.count == count else {
            resolvedByDevice[deviceID] = nil
            throw Self.changed(deviceID: deviceID)
        }
        return DaemonDeviceModelChunk(
            deviceID: deviceID,
            sha256: sha256,
            byteCount: byteCount,
            offset: offset,
            data: data
        )
    }

    private func resolve(
        file: DaemonDeviceModelFile,
        deviceID: DeviceID
    ) async throws -> DaemonDeviceModelResolution {
        let identity: FileIdentity
        do {
            identity = try Self.identity(of: file.url)
        } catch {
            Self.logger.debug(
                "The host model file is unreadable",
                [
                    "deviceId": .id(deviceID.rawValue),
                    "cause": .error(error),
                ]
            )
            throw Self.unavailable(reason: "model_unavailable", deviceID: deviceID)
        }
        guard (1 ... Self.maximumModelBytes).contains(identity.size) else {
            Self.logger.debug(
                "The host model file is empty or too large to serve",
                [
                    "deviceId": .id(deviceID.rawValue),
                    "byteCount": .public(identity.size),
                ]
            )
            throw Self.unavailable(reason: "model_unavailable", deviceID: deviceID)
        }
        let sourceRevision = "\(file.sourceDescription)@\(Int64(identity.modifiedAt.rounded(.down)))"
        guard !file.sourceDescription.isEmpty,
              !file.sourceDescription.hasPrefix("/"),
              sourceRevision.utf8.count <= Self.maximumSourceRevisionBytes
        else {
            throw TrailError(
                code: .internal,
                message: "The host described the device model with an invalid source revision."
            )
        }

        let sha256 = try await digest(for: identity, url: file.url)
        // Hashing reads the whole file: it must still be the same file afterwards.
        guard Self.currentIdentity(of: file.url, deviceID: deviceID) == identity else {
            digests[identity] = nil
            throw Self.changed(deviceID: deviceID)
        }
        let resolution = DaemonDeviceModelResolution(
            deviceID: deviceID,
            kind: file.kind,
            format: file.format,
            sha256: sha256,
            byteCount: identity.size,
            sourceRevision: sourceRevision,
            variants: file.variants
        )
        resolvedByDevice[deviceID] = Resolved(file: file, identity: identity, resolution: resolution)
        // Only digests some device still points at are worth keeping.
        let live = Set(resolvedByDevice.values.map(\.identity))
        digests = digests.filter { live.contains($0.key) }
        return resolution
    }

    private func digest(for identity: FileIdentity, url: URL) async throws -> String {
        if let digest = digests[identity] { return digest }
        if let task = digestTasks[identity] { return try await task.value }
        let task = Task.detached(priority: .utility) {
            try Self.sha256(of: url, expectedSize: identity.size)
        }
        digestTasks[identity] = task
        defer { digestTasks[identity] = nil }
        let digest = try await task.value
        digests[identity] = digest
        return digest
    }

    private func requireUnchanged(_ resolved: Resolved, deviceID: DeviceID) throws {
        guard Self.currentIdentity(of: resolved.file.url, deviceID: deviceID) == resolved.identity else {
            resolvedByDevice[deviceID] = nil
            throw Self.changed(deviceID: deviceID)
        }
    }

    /// The file's identity now; nil (logged) when it is gone or no longer a regular file.
    private static func currentIdentity(of url: URL, deviceID: DeviceID) -> FileIdentity? {
        do {
            return try identity(of: url)
        } catch {
            logger.debug(
                "The resolved device model file is gone",
                [
                    "deviceId": .id(deviceID.rawValue),
                    "cause": .error(error),
                ]
            )
            return nil
        }
    }

    static func identity(of url: URL) throws -> FileIdentity {
        let path = url.standardizedFileURL.path
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.intValue,
              let modifiedAt = attributes[.modificationDate] as? Date
        else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The device model is not a regular file."
            )
        }
        let fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        return FileIdentity(
            path: path,
            fileNumber: fileNumber,
            size: size,
            modifiedAt: modifiedAt.timeIntervalSince1970
        )
    }

    private static func sha256(of url: URL, expectedSize: Int) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer {
            do {
                try handle.close()
            } catch {
                logger.debug(
                    "Closing the device model file after hashing failed",
                    ["cause": .error(error)]
                )
            }
        }
        var hasher = SHA256()
        var total = 0
        while let data = try handle.read(upToCount: hashReadBytes), !data.isEmpty {
            hasher.update(data: data)
            total += data.count
            guard total <= expectedSize else { break }
        }
        guard total == expectedSize else {
            throw TrailError(
                code: .observationStale,
                message: "The device model changed while it was being read.",
                details: [.init(key: "reason", value: "asset_changed")]
            )
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func unavailable(reason: String, deviceID: DeviceID) -> TrailError {
        let message = switch reason {
        case "device_not_foldable": "This device has no hinge, so it has no 3D model."
        default: "The host has no 3D model for this device."
        }
        return TrailError(
            code: .capabilityUnavailable,
            message: message,
            details: [
                .init(key: "deviceId", value: deviceID.rawValue),
                .init(key: "reason", value: reason),
            ]
        )
    }

    private static func changed(deviceID: DeviceID) -> TrailError {
        TrailError(
            code: .observationStale,
            message: "The device model changed since it was resolved; resolve it again.",
            details: [
                .init(key: "deviceId", value: deviceID.rawValue),
                .init(key: "reason", value: "asset_changed"),
            ]
        )
    }

    private static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { byte in
            (48 ... 57).contains(byte) || (97 ... 102).contains(byte)
        }
    }
}

/// The host has no model to offer (non-macOS daemons, tests that never resolve one).
// periphery:ignore - used in the non-TrailMedia (#else) branch of XcodeDeviceModelSource.swift
struct UnavailableDeviceModelSource: DaemonDeviceModelSource {
    func modelFile(
        for deviceID: DeviceID,
        hardwareModel: String?,
        fold: DeviceFoldState
    ) async -> DaemonDeviceModelFile? {
        _ = deviceID
        _ = hardwareModel
        _ = fold
        return nil
    }
}
