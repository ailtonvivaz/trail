import Foundation
import Synchronization
import Testing
import TrailCoreAPI

@testable import TrailClient

@Suite("TrailClient device model wire")
struct TrailClientDeviceModelWireTests {
    @Test("The descriptor maps; a path-like revision or a bad digest is refused")
    func descriptorMapping() throws {
        let model = try DeviceModelWireMapper.descriptor(wireDescriptor())
        #expect(model.deviceID == modelDeviceID)
        #expect(model.kind == .foldable3d)
        #expect(model.format == .usdz)
        #expect(model.byteCount == modelData.count)
        #expect(model.sha256 == modelSHA256)
        #expect(model.variants == ["Dark", "Light"])
        #expect(model.metadata.correlationID == "corr-device-model")

        var leaking = wireDescriptor()
        leaking.sourceRevision = "/Applications/Xcode.app/Contents/SharedFrameworks/V68.usdz"
        #expect(throws: TrailClientError.self) { try DeviceModelWireMapper.descriptor(leaking) }

        var badDigest = wireDescriptor()
        badDigest.sha256 = String(repeating: "A", count: 64)
        #expect(throws: TrailClientError.self) { try DeviceModelWireMapper.descriptor(badDigest) }

        var tooLarge = wireDescriptor()
        tooLarge.byteCount = DeviceModelDescriptor.maximumByteCount + 1
        #expect(throws: TrailClientError.self) { try DeviceModelWireMapper.descriptor(tooLarge) }
    }

    @Test("A chunk must carry the range, size and digest it was asked for")
    func chunkHeaders() async throws {
        let model = try DeviceModelWireMapper.descriptor(wireDescriptor())
        let good = try await DeviceModelWireMapper.chunk(
            chunkResponse(offset: 4, count: 6),
            descriptor: model,
            offset: 4,
            length: 6
        )
        #expect(good == modelData.subdata(in: 4 ..< 10))

        // The last chunk is short: asking for more than remains is answered with what remains.
        let tail = try await DeviceModelWireMapper.chunk(
            chunkResponse(offset: 8, count: modelData.count - 8),
            descriptor: model,
            offset: 8,
            length: 4_096
        )
        #expect(tail == modelData.subdata(in: 8 ..< modelData.count))

        await #expect(throws: TrailClientError.self) {
            _ = try await DeviceModelWireMapper.chunk(
                chunkResponse(offset: 0, count: 6),
                descriptor: model,
                offset: 4,
                length: 6
            )
        }
        await #expect(throws: TrailClientError.self) {
            _ = try await DeviceModelWireMapper.chunk(
                chunkResponse(offset: 4, count: 6, sha256: String(repeating: "0", count: 64)),
                descriptor: model,
                offset: 4,
                length: 6
            )
        }
    }

    @Test("Chunks assemble into a file whose size and sha256 match the descriptor")
    func downloadAssembles() async throws {
        let model = try DeviceModelWireMapper.descriptor(wireDescriptor())
        let requests = Mutex<[[Int]]>([])
        let downloader = DeviceModelDownloader(chunkBytes: 5) { offset, length in
            requests.withLock { $0.append([offset, length]) }
            return modelData.subdata(in: offset ..< offset + length)
        }
        let directory = temporaryDirectory()
        defer { removeDirectory(directory) }

        let file = try await downloader.download(model, into: directory)

        #expect(try Data(contentsOf: file) == modelData)
        #expect(file.pathExtension == "usdz")
        #expect(requests.withLock { $0 } == [[0, 5], [5, 5], [10, 2]])
    }

    @Test("A wrong digest or a short chunk fails integrity and leaves no file behind")
    func downloadRejectsCorruption() async throws {
        let model = try DeviceModelWireMapper.descriptor(wireDescriptor())
        let directory = temporaryDirectory()
        defer { removeDirectory(directory) }

        let corrupted = DeviceModelDownloader(chunkBytes: 4) { offset, length in
            var data = modelData.subdata(in: offset ..< offset + length)
            if offset == 4 { data[data.startIndex] ^= 0xff }
            return data
        }
        let digestError = await clientError { _ = try await corrupted.download(model, into: directory) }
        #expect(digestError?.code == .protocolMismatch)
        #expect(digestError?.details.contains(.init(key: "reason", value: "integrity")) == true)

        let short = DeviceModelDownloader(chunkBytes: 4) { offset, length in
            modelData.subdata(in: offset ..< offset + max(0, length - 1))
        }
        let lengthError = await clientError { _ = try await short.download(model, into: directory) }
        #expect(lengthError?.details.contains(.init(key: "reason", value: "integrity")) == true)

        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(leftovers.isEmpty)
    }
}

private let modelDeviceID = "ios-simulator:model-device"
private let modelData = Data((0 ..< 12).map { UInt8($0 * 17) })
private let modelSHA256 = ScreenshotWireMapper.sha256(modelData)

private func wireDescriptor() -> Components.Schemas.DeviceModelDescriptor {
    .init(
        deviceId: modelDeviceID,
        kind: .foldable3d,
        format: .usdz,
        sha256: modelSHA256,
        byteCount: modelData.count,
        sourceRevision: "xcode-17A1:SharedFrameworks/V68.usdz@1700000000",
        variants: ["Dark", "Light"],
        metadata: .init(
            protocolVersion: .init(
                major: Int(TrailProtocolVersion.current.major),
                minor: Int(TrailProtocolVersion.current.minor)
            ),
            correlationId: "corr-device-model"
        )
    )
}

private func chunkResponse(
    offset: Int,
    count: Int,
    sha256: String = modelSHA256
) -> Operations.ReadDeviceModelAsset.Output.Ok {
    .init(
        headers: .init(
            xTrailProtocolVersion: TrailProtocolVersion.current.description,
            xTrailDeviceID: modelDeviceID,
            xTrailAssetSHA256: sha256,
            xTrailAssetByteCount: modelData.count,
            contentRange: "bytes \(offset)-\(offset + count - 1)/\(modelData.count)",
            contentLength: count
        ),
        body: .binary(.init(modelData.subdata(in: offset ..< offset + count)))
    )
}

private func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("trail-device-model-client-\(UUID().uuidString)", isDirectory: true)
}

private func removeDirectory(_ url: URL) {
    do {
        try FileManager.default.removeItem(at: url)
    } catch {
        Issue.record("Could not remove the test directory: \(error)")
    }
}

private func clientError(_ body: () async throws -> Void) async -> TrailClientError? {
    do {
        try await body()
        return nil
    } catch let error as TrailClientError {
        return error
    } catch {
        Issue.record("Unexpected error type: \(error)")
        return nil
    }
}
