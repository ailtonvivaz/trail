import Crypto
import Foundation
import TrailLogging
import OpenAPIRuntime
import TrailCoreAPI

/// Validates the device model descriptor and its chunks.
enum DeviceModelWireMapper {
    static let maximumChunkBytes = 4 * 1_024 * 1_024
    static let maximumSourceRevisionBytes = 256
    static let maximumVariants = 8

    static func descriptor(
        _ source: Components.Schemas.DeviceModelDescriptor
    ) throws -> DeviceModelDescriptor {
        guard isCanonicalIdentifier(source.deviceId) else { throw invalid("descriptor.deviceId") }
        guard let kind = DeviceModelKind(rawValue: source.kind.rawValue) else {
            throw invalid("descriptor.kind")
        }
        guard let format = DeviceModelFormat(rawValue: source.format.rawValue) else {
            throw invalid("descriptor.format")
        }
        guard isCanonicalDigest(source.sha256) else { throw invalid("descriptor.sha256") }
        guard (1 ... DeviceModelDescriptor.maximumByteCount).contains(source.byteCount) else {
            throw invalid("descriptor.byteCount")
        }
        // A revision that looks like an absolute path is a daemon leaking a host path.
        guard isCanonicalIdentifier(source.sourceRevision),
              source.sourceRevision.utf8.count <= maximumSourceRevisionBytes,
              !source.sourceRevision.hasPrefix("/")
        else {
            throw invalid("descriptor.sourceRevision")
        }
        guard source.variants.count <= maximumVariants,
              source.variants.allSatisfy({ isCanonicalIdentifier($0) && $0.utf8.count <= 64 }),
              Set(source.variants).count == source.variants.count
        else {
            throw invalid("descriptor.variants")
        }
        return DeviceModelDescriptor(
            deviceID: source.deviceId,
            kind: kind,
            format: format,
            sha256: source.sha256,
            byteCount: source.byteCount,
            sourceRevision: source.sourceRevision,
            variants: source.variants,
            metadata: try GeneratedModelMapper.metadata(source.metadata)
        )
    }

    /// One chunk, checked against the descriptor and the range asked for.
    static func chunk(
        _ response: Operations.ReadDeviceModelAsset.Output.Ok,
        descriptor: DeviceModelDescriptor,
        offset: Int,
        length: Int
    ) async throws -> Data {
        let headers = response.headers
        let expected = min(length, descriptor.byteCount - offset)
        let last = offset + expected - 1
        guard headers.xTrailDeviceID == descriptor.deviceID,
              headers.xTrailAssetSHA256 == descriptor.sha256,
              headers.xTrailAssetByteCount == descriptor.byteCount,
              headers.contentRange == "bytes \(offset)-\(last)/\(descriptor.byteCount)",
              headers.contentLength == expected
        else {
            throw invalid("asset.headers")
        }
        let body: HTTPBody = switch response.body {
        case let .binary(value): value
        }
        let data: Data
        do {
            data = try await Data(collecting: body, upTo: expected)
        } catch {
            throw invalid("asset.body")
        }
        guard data.count == expected else { throw invalid("asset.body.length") }
        return data
    }

    private static func isCanonicalIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isCanonicalDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { byte in
            (48 ... 57).contains(byte) || (97 ... 102).contains(byte)
        }
    }

    static func invalid(_ field: String) -> TrailClientError {
        TrailClientError(
            code: .protocolMismatch,
            message: "The daemon returned an invalid device model response.",
            details: [.init(key: "field", value: field)]
        )
    }
}

/// Assembles a device model from bounded chunks into a file the caller owns, then proves it:
/// a wrong size or digest deletes the file and fails `protocolMismatch` with
/// `reason=integrity`.
struct DeviceModelDownloader: Sendable {
    typealias ChunkReader = @Sendable (_ offset: Int, _ length: Int) async throws -> Data

    private static let logger = TrailLogger(.client, "device-model")

    let chunkBytes: Int
    let readChunk: ChunkReader

    init(chunkBytes: Int = DeviceModelWireMapper.maximumChunkBytes, readChunk: @escaping ChunkReader) {
        self.chunkBytes = min(max(1, chunkBytes), DeviceModelWireMapper.maximumChunkBytes)
        self.readChunk = readChunk
    }

    func download(_ descriptor: DeviceModelDescriptor, into directory: URL) async throws -> URL {
        guard DeviceModelWireMapper.isCanonicalDigest(descriptor.sha256),
              (1 ... DeviceModelDescriptor.maximumByteCount).contains(descriptor.byteCount)
        else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "The device model descriptor is invalid."
            )
        }
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(
            "trail-device-model-\(UUID().uuidString.lowercased()).\(descriptor.format.fileExtension)"
        )
        guard manager.createFile(atPath: destination.path, contents: nil) else {
            throw TrailClientError(
                code: .internal,
                message: "The device model file could not be created.",
                details: [.init(key: "directory", value: directory.path)]
            )
        }
        do {
            try await write(descriptor, to: destination)
            return destination
        } catch {
            Self.remove(destination)
            throw error
        }
    }

    private func write(_ descriptor: DeviceModelDescriptor, to destination: URL) async throws {
        let handle = try FileHandle(forWritingTo: destination)
        defer {
            do {
                try handle.close()
            } catch {
                Self.logger.debug(
                    "Closing the downloaded device model failed",
                    ["cause": .error(error)]
                )
            }
        }
        var hasher = SHA256()
        var offset = 0
        while offset < descriptor.byteCount {
            try Task.checkCancellation()
            let length = min(chunkBytes, descriptor.byteCount - offset)
            let data = try await readChunk(offset, length)
            guard data.count == length else {
                throw Self.integrity("chunk.length", descriptor: descriptor)
            }
            hasher.update(data: data)
            try handle.write(contentsOf: data)
            offset += data.count
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard offset == descriptor.byteCount, digest == descriptor.sha256 else {
            throw Self.integrity("sha256", descriptor: descriptor)
        }
        try handle.synchronize()
    }

    private static func integrity(_ field: String, descriptor: DeviceModelDescriptor) -> TrailClientError {
        TrailClientError(
            code: .protocolMismatch,
            message: "The downloaded device model does not match its descriptor.",
            details: [
                .init(key: "reason", value: "integrity"),
                .init(key: "field", value: field),
                .init(key: "sha256", value: descriptor.sha256),
            ]
        )
    }

    private static func remove(_ url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            logger.debug(
                "Removing a failed device model download failed",
                [
                    "path": .private(url.path),
                    "cause": .error(error),
                ]
            )
        }
    }
}
