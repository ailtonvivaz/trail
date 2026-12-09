import Crypto
import Foundation
import OpenAPIRuntime
import Testing
import TrailRuntime
import TrailAPITypes

@testable import TrailDaemon

@Suite("Daemon device model store", .timeLimit(.minutes(1)))
struct DaemonDeviceModelStoreTests {
    @Test("A foldable resolves a content-addressed descriptor with no absolute host path")
    func resolvesDescriptor() async throws {
        let fixture = try DeviceModelFixture.make(bytes: 10_000)
        defer { fixture.remove() }

        let model = try await fixture.application.resolveDeviceModel(
            deviceID: fixture.deviceID,
            owner: try modelOwner(1)
        )

        #expect(model.deviceID == fixture.deviceID)
        #expect(model.kind == .foldable3d)
        #expect(model.format == .usdz)
        #expect(model.byteCount == 10_000)
        #expect(model.sha256 == sha256Hex(fixture.contents))
        #expect(model.variants == ["Dark", "Light"])
        #expect(model.sourceRevision.hasPrefix("xcode-17A1:SharedFrameworks/Fake/V68.usdz@"))
        #expect(!model.sourceRevision.hasPrefix("/"))
        #expect(!model.sourceRevision.contains(fixture.directory.path))
        #expect(model.sourceRevision.utf8.count <= 256)

        // The descriptor on the wire carries the same neutral fields.
        let wire = try DaemonWireMapper.deviceModel(
            model,
            correlationID: "corr-model",
            protocolVersion: .current
        )
        #expect(wire.sha256 == model.sha256)
        #expect(wire.kind == .foldable3d)
        #expect(wire.format == .usdz)
        #expect(!wire.sourceRevision.contains(fixture.directory.path))

        // Resolving again reuses the digest of the same file.
        let again = try await fixture.application.resolveDeviceModel(
            deviceID: fixture.deviceID,
            owner: try modelOwner(2)
        )
        #expect(again == model)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("Chunks reassemble the file, the last one is short and the range headers say so")
    func chunksReassemble() async throws {
        let size = DaemonDeviceModelStore.maximumChunkBytes + 1_234
        let fixture = try DeviceModelFixture.make(bytes: size)
        defer { fixture.remove() }
        let model = try await fixture.application.resolveDeviceModel(
            deviceID: fixture.deviceID,
            owner: try modelOwner(1)
        )

        let first = try await fixture.application.readDeviceModelChunk(
            deviceID: fixture.deviceID,
            sha256: model.sha256,
            offset: 0,
            length: DaemonDeviceModelStore.maximumChunkBytes
        )
        let second = try await fixture.application.readDeviceModelChunk(
            deviceID: fixture.deviceID,
            sha256: model.sha256,
            offset: first.data.count,
            length: DaemonDeviceModelStore.maximumChunkBytes
        )
        #expect(first.data.count == DaemonDeviceModelStore.maximumChunkBytes)
        #expect(second.data.count == 1_234)
        #expect(first.data + second.data == fixture.contents)
        #expect(second.byteCount == size)

        let headers = DaemonWireMapper.deviceModelChunkHeaders(second, protocolVersion: .current)
        #expect(headers.contentRange == "bytes \(first.data.count)-\(size - 1)/\(size)")
        #expect(headers.contentLength == 1_234)
        #expect(headers.xTrailAssetByteCount == size)
        #expect(headers.xTrailAssetSHA256 == model.sha256)

        // An arbitrary offset reads exactly that range.
        let middle = try await fixture.application.readDeviceModelChunk(
            deviceID: fixture.deviceID,
            sha256: model.sha256,
            offset: 100,
            length: 50
        )
        #expect(middle.data == fixture.contents.subdata(in: 100 ..< 150))
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("Chunk requests are bounded and only serve the file resolved for that digest")
    func chunkRequestsAreBounded() async throws {
        let fixture = try DeviceModelFixture.make(bytes: 2_048)
        defer { fixture.remove() }

        // Nothing resolved yet: no file is served, no Session is opened.
        let unresolved = await errorOf {
            _ = try await fixture.application.readDeviceModelChunk(
                deviceID: fixture.deviceID,
                sha256: sha256Hex(fixture.contents),
                offset: 0,
                length: 10
            )
        }
        #expect(unresolved?.code == .capabilityUnavailable)
        #expect(try await fixture.application.sessionSnapshots().isEmpty)

        let model = try await fixture.application.resolveDeviceModel(
            deviceID: fixture.deviceID,
            owner: try modelOwner(1)
        )
        let cases: [(String, Int, Int, TrailErrorCode)] = [
            (String(repeating: "a", count: 64), 0, 10, .capabilityUnavailable),
            ("../../etc/passwd", 0, 10, .invalidArgument),
            (model.sha256, 2_048, 10, .invalidArgument),
            (model.sha256, -1, 10, .invalidArgument),
            (model.sha256, 0, 0, .invalidArgument),
            (model.sha256, 0, DaemonDeviceModelStore.maximumChunkBytes + 1, .invalidArgument),
        ]
        for (digest, offset, length, expected) in cases {
            let error = await errorOf {
                _ = try await fixture.application.readDeviceModelChunk(
                    deviceID: fixture.deviceID,
                    sha256: digest,
                    offset: offset,
                    length: length
                )
            }
            #expect(error?.code == expected, "\(digest) \(offset) \(length)")
        }
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("A model that changed on disk fails asset_changed until resolved again")
    func changedModelFails() async throws {
        let fixture = try DeviceModelFixture.make(bytes: 4_096)
        defer { fixture.remove() }
        let model = try await fixture.application.resolveDeviceModel(
            deviceID: fixture.deviceID,
            owner: try modelOwner(1)
        )

        let replaced = Data(repeating: 7, count: 4_096)
        try replaced.write(to: fixture.modelURL)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: 120)],
            ofItemAtPath: fixture.modelURL.path
        )

        let error = await errorOf {
            _ = try await fixture.application.readDeviceModelChunk(
                deviceID: fixture.deviceID,
                sha256: model.sha256,
                offset: 0,
                length: 1_024
            )
        }
        #expect(error?.code == .observationStale)
        #expect(error?.details.contains(.init(key: "reason", value: "asset_changed")) == true)

        // The stale digest is forgotten; resolving again describes the new file.
        let stale = await errorOf {
            _ = try await fixture.application.readDeviceModelChunk(
                deviceID: fixture.deviceID,
                sha256: model.sha256,
                offset: 0,
                length: 1_024
            )
        }
        #expect(stale?.code == .capabilityUnavailable)
        let fresh = try await fixture.application.resolveDeviceModel(
            deviceID: fixture.deviceID,
            owner: try modelOwner(2)
        )
        #expect(fresh.sha256 == sha256Hex(replaced))
        #expect(fresh.sha256 != model.sha256)
        #expect(fresh.sourceRevision != model.sourceRevision)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("Over the handler: the descriptor and a chunk carry the range headers")
    func handlerServesModel() async throws {
        let fixture = try DeviceModelFixture.make(bytes: 3_000)
        defer { fixture.remove() }
        let handler = DaemonOpenAPIHandler(
            application: fixture.application,
            correlationGenerator: FixedCorrelationIDGenerator(value: "corr-device-model")
        )
        let request = Components.Schemas.OutputRequest(
            deviceId: fixture.deviceID.rawValue,
            clientKind: .test,
            clientInstanceId: "device-model-handler"
        )

        guard case let .ok(resolved) = try await handler.resolveDeviceModel(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(request)
        )) else {
            Issue.record("Expected the device model to resolve.")
            return
        }
        let descriptor = try resolved.body.json
        #expect(descriptor.byteCount == 3_000)

        guard case let .ok(chunk) = try await handler.readDeviceModelAsset(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(
                deviceId: fixture.deviceID.rawValue,
                sha256: descriptor.sha256,
                offset: 1_000,
                length: 4_000,
                clientKind: .test,
                clientInstanceId: "device-model-handler"
            ))
        )) else {
            Issue.record("Expected a device model chunk.")
            return
        }
        #expect(chunk.headers.contentRange == "bytes 1000-2999/3000")
        #expect(chunk.headers.contentLength == 2_000)
        #expect(chunk.headers.xTrailAssetSHA256 == descriptor.sha256)
        #expect(chunk.headers.xTrailDeviceID == fixture.deviceID.rawValue)
        let body = try await Data(collecting: chunk.body.binary, upTo: 4_000)
        #expect(body == fixture.contents.subdata(in: 1_000 ..< 3_000))
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("A single-panel iOS device fails device_not_foldable")
    func singlePanelNotFoldable() async throws {
        let fixture = try DeviceModelFixture.make(bytes: 64, foldable: false)
        defer { fixture.remove() }
        let error = await errorOf {
            _ = try await fixture.application.resolveDeviceModel(
                deviceID: fixture.deviceID,
                owner: try modelOwner(1)
            )
        }
        #expect(error?.code == .capabilityUnavailable)
        #expect(error?.details.contains(.init(key: "reason", value: "device_not_foldable")) == true)
        #expect(await fixture.source.calls() == 0)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("An Android device (no fold capability) fails device_not_foldable")
    func androidNotFoldable() async throws {
        let fixture = try DeviceModelFixture.make(bytes: 64, namespace: .androidEmulator)
        defer { fixture.remove() }
        let error = await errorOf {
            _ = try await fixture.application.resolveDeviceModel(
                deviceID: fixture.deviceID,
                owner: try modelOwner(1)
            )
        }
        #expect(error?.code == .capabilityUnavailable)
        #expect(error?.details.contains(.init(key: "reason", value: "device_not_foldable")) == true)
        #expect(await fixture.source.calls() == 0)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("A foldable whose model the host lacks fails model_unavailable")
    func missingModelUnavailable() async throws {
        let fixture = try DeviceModelFixture.make(bytes: 64, hostHasModel: false)
        defer { fixture.remove() }
        let error = await errorOf {
            _ = try await fixture.application.resolveDeviceModel(
                deviceID: fixture.deviceID,
                owner: try modelOwner(1)
            )
        }
        #expect(error?.code == .capabilityUnavailable)
        #expect(error?.details.contains(.init(key: "reason", value: "model_unavailable")) == true)

        // A located file that is gone is the same answer.
        let gone = try DeviceModelFixture.make(bytes: 64)
        defer { gone.remove() }
        try FileManager.default.removeItem(at: gone.modelURL)
        let goneError = await errorOf {
            _ = try await gone.application.resolveDeviceModel(
                deviceID: gone.deviceID,
                owner: try modelOwner(2)
            )
        }
        #expect(goneError?.details.contains(.init(key: "reason", value: "model_unavailable")) == true)
        _ = await (await fixture.application.beginShutdown()).value
        _ = await (await gone.application.beginShutdown()).value
    }
}

// MARK: - Fixture

private struct DeviceModelFixture {
    let deviceID: DeviceID
    let directory: URL
    let modelURL: URL
    let contents: Data
    let source: FakeModelSource
    let application: DaemonApplication

    static func make(
        bytes: Int,
        namespace: DeviceNamespace = .iOSSimulator,
        foldable: Bool = true,
        hostHasModel: Bool = true
    ) throws -> Self {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-device-model-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let modelURL = directory.appendingPathComponent("V68.usdz")
        let contents = Data((0 ..< bytes).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        try contents.write(to: modelURL)

        let deviceID = try DeviceID(namespace: namespace, nativeIdentifier: "model-fixture")
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: namespace == .iOSSimulator ? .iOS : .android,
            environment: namespace == .iOSSimulator ? .simulator : .emulator,
            name: "Model Fixture",
            runtime: "Test",
            observedState: .started,
            bootIdentity: "boot-model",
            observedMonotonicNanoseconds: 1
        )
        let source = FakeModelSource(url: hostHasModel ? modelURL : nil)
        let adapter = ModelSessionAdapter(
            device: device,
            namespace: namespace,
            // Android has no fold provider at all; a single-panel iOS device has one that says
            // there is no hinge.
            connection: namespace == .androidEmulator
                ? .plain
                : (foldable ? .foldable : .singlePanel)
        )
        let application = DaemonApplication(
            runtimeService: try DaemonRuntimeService(
                daemonBootID: "daemon-device-model-test",
                adapters: [adapter]
            ),
            deviceFrameCacheDirectory: directory.appendingPathComponent("frames", isDirectory: true),
            deviceModelSource: source
        )
        return Self(
            deviceID: deviceID,
            directory: directory,
            modelURL: modelURL,
            contents: contents,
            source: source,
            application: application
        )
    }

    func remove() {
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            Issue.record("Could not remove the model fixture: \(error)")
        }
    }
}

private actor FakeModelSource: DaemonDeviceModelSource {
    private let url: URL?
    private var callCount = 0

    init(url: URL?) {
        self.url = url
    }

    func modelFile(
        for deviceID: DeviceID,
        hardwareModel: String?,
        fold: DeviceFoldState
    ) async -> DaemonDeviceModelFile? {
        _ = (deviceID, hardwareModel, fold)
        callCount += 1
        guard let url else { return nil }
        return DaemonDeviceModelFile(
            url: url,
            kind: .foldable3d,
            format: .usdz,
            sourceDescription: "xcode-17A1:SharedFrameworks/Fake/V68.usdz",
            variants: ["Dark", "Light"]
        )
    }

    func calls() -> Int { callCount }
}

private enum ModelConnectionKind: Sendable {
    case foldable
    case singlePanel
    case plain
}

private struct ModelSessionAdapter: SessionAdapter {
    let adapterID = "device-model-test-adapter"
    let namespace: DeviceNamespace
    let device: DeviceDescriptor
    let connection: ModelConnectionKind

    init(device: DeviceDescriptor, namespace: DeviceNamespace, connection: ModelConnectionKind) {
        self.device = device
        self.namespace = namespace
        self.connection = connection
    }

    func discoverDevices() async throws -> [DeviceDescriptor] { [device] }

    func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        guard deviceID == device.deviceID else {
            throw TrailError(code: .deviceNotFound, message: "The test device was not found.")
        }
        return device
    }

    func createSession(
        for device: DeviceDescriptor,
        token: GenerationToken,
        policy: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        _ = (device, token, policy)
        switch connection {
        case .foldable: return FoldConnection(multiPanel: true)
        case .singlePanel: return FoldConnection(multiPanel: false)
        case .plain: return PlainConnection()
        }
    }

    func recoverSessionAbsence(for deviceID: DeviceID) async -> SessionTeardownReport {
        _ = deviceID
        return SessionTeardownReport(resourceAbsenceProven: true)
    }

    func shutdownAdapter() async -> [CleanupFailure] { [] }
}

/// The iOS provider's fold capability: a single-panel device answers it has no hinge.
private struct FoldConnection: DeviceFoldConnection {
    let multiPanel: Bool

    func ping() async throws {}

    func foldState() async throws -> DeviceFoldState {
        guard multiPanel else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This device has a single display and no hinge.",
                details: [.init(key: "capability", value: "fold")]
            )
        }
        return try DeviceFoldState(
            posture: .unfolded,
            hingeAngleDegrees: 180,
            displayIdentifier: 1,
            panelCount: 2,
            supportedPoses: DevicePose.allCases
        )
    }

    func changeFold(_ request: DeviceFoldChangeRequest) async throws -> DeviceFoldState {
        _ = request
        return try await foldState()
    }

    func driveFold(_ drive: DeviceFoldDrive) async throws {
        _ = drive
    }

    func shutdown() async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }
}

private struct PlainConnection: DeviceSessionConnection {
    func ping() async throws {}

    func shutdown() async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }
}

// MARK: - Helpers

private func modelOwner(_ index: Int) throws -> SessionOwnerRequest {
    try SessionOwnerRequest(
        clientKind: .test,
        clientInstanceID: "device-model-test-\(index)",
        operation: "device-model.resolve",
        correlationID: "corr-device-model-\(index)"
    )
}

private func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func errorOf(_ body: () async throws -> Void) async -> TrailError? {
    do {
        try await body()
        return nil
    } catch let error as TrailError {
        return error
    } catch {
        Issue.record("Unexpected error type: \(error)")
        return nil
    }
}

private struct FixedCorrelationIDGenerator: DaemonCorrelationIDGenerating {
    let value: String

    func makeCorrelationID() -> String { value }
}
