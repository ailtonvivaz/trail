import Foundation
import Testing
import TrailCoreAPI

@testable import TrailClient

@Suite("TrailClient device frame wire")
struct TrailClientDeviceFrameWireTests {
    @Test("Descriptor and content-addressed asset materialize one validated frame")
    func materializesDescriptorAndAsset() async throws {
        let api = DeviceFrameAPIStub()
        let wire = CoreOpenAPIWire(api: api, requestedProtocol: .current)

        let frame = try await wire.resolveDeviceFrame(
            deviceID: deviceFrameDeviceID,
            clientKind: .desktop,
            clientInstanceID: "desktop-frame-test"
        )

        let descriptorInput = try #require(await api.recordedDescriptorInput())
        #expect(descriptorInput.headers.xTrailProtocolVersion == deviceFrameProtocolText)
        let descriptorRequest: Components.Schemas.OutputRequest = switch descriptorInput.body {
        case let .json(body): body
        }
        #expect(descriptorRequest.deviceId == deviceFrameDeviceID)
        #expect(descriptorRequest.clientKind == .desktop)
        #expect(descriptorRequest.clientInstanceId == "desktop-frame-test")

        let assetInputs = await api.recordedAssetInputs()
        let assetInput = try #require(assetInputs.first)
        #expect(assetInputs.count == 1)
        #expect(assetInput.headers.xTrailProtocolVersion == deviceFrameProtocolText)
        let assetRequest: Components.Schemas.DeviceFrameAssetRequest = switch assetInput.body {
        case let .json(body): body
        }
        #expect(assetRequest.deviceId == deviceFrameDeviceID)
        #expect(assetRequest.revision == deviceFrameRevision)
        #expect(assetRequest.sha256 == deviceFrameAssetSHA256)
        #expect(assetRequest.clientKind == .desktop)
        #expect(assetRequest.clientInstanceId == "desktop-frame-test")

        #expect(frame.deviceID == deviceFrameDeviceID)
        #expect(frame.sessionID == "session-device-frame")
        #expect(frame.generation == 7)
        #expect(frame.resolvedAtMonotonicNanoseconds == 900)
        #expect(frame.sourceRevision == "fixture-frame-v1")
        #expect(frame.revision == deviceFrameRevision)
        #expect(frame.screenGeometry.pixelSize == .init(width: 200, height: 400))
        #expect(frame.frameSize == .init(width: 240, height: 480))
        #expect(frame.displayRect == .init(x: 20, y: 40, width: 200, height: 400))
        #expect(frame.cornerRadii == .init(topLeft: 16, topRight: 16, bottomRight: 18, bottomLeft: 18))
        let layer = try #require(frame.layers.first)
        #expect(frame.layers.count == 1)
        #expect(layer.role == .shellUnderlay)
        #expect(layer.maskPolarity == nil)
        #expect(layer.contentType == "image/png")
        #expect(layer.data == deviceFrameAssetData)
        #expect(layer.data.count == 3)
        #expect(layer.sha256 == deviceFrameAssetSHA256)
        #expect(frame.metadata.protocolVersion == .current)
        #expect(frame.metadata.correlationID == "corr-device-frame")
    }

    @Test("A Session-less shell names neither Session nor generation; half provenance fails")
    func sessionLessShellProvenance() throws {
        var shell = deviceFrameDescriptor()
        shell.sessionId = nil
        shell.generation = nil
        let mapped = try DeviceFrameWireMapper.descriptor(shell)
        #expect(mapped.sessionID == nil)
        #expect(mapped.generation == nil)

        var half = deviceFrameDescriptor()
        half.generation = nil
        let failure = #expect(throws: TrailClientError.self) {
            _ = try DeviceFrameWireMapper.descriptor(half)
        }
        #expect(failure?.code == .protocolMismatch)
        #expect(failure?.details.map(\.value) == ["descriptor.provenance"])
    }

    @Test(
        "Mismatched asset metadata or bytes fail closed",
        arguments: DeviceFrameAssetFailure.allCases
    )
    fileprivate func rejectsUntrustedAsset(_ failure: DeviceFrameAssetFailure) async {
        let api = DeviceFrameAPIStub(assetFailure: failure)
        let wire = CoreOpenAPIWire(api: api, requestedProtocol: .current)

        do {
            _ = try await wire.resolveDeviceFrame(
                deviceID: deviceFrameDeviceID,
                clientKind: .test,
                clientInstanceID: "device-frame-failure-test"
            )
            Issue.record("An untrusted device frame asset must not materialize")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
            #expect(error.details == [.init(key: "field", value: failure.expectedField)])
        } catch {
            Issue.record("Expected TrailClientError, received \(error)")
        }
    }
}

private let deviceFrameDeviceID = "ios-simulator:11111111-2222-3333-4444-555555555555"
private let deviceFrameRevision = String(repeating: "a", count: 64)
private let deviceFrameAssetData = Data([1, 2, 3])
private let deviceFrameAssetSHA256 =
    "039058c6f2c0cb492c533b0a4d14ef77cc0f78abccced5287d84a1a2011cfb81"
private let deviceFrameProtocolText = TrailProtocolVersion.current.description
private let deviceFrameWireProtocol = Components.Schemas.ProtocolVersion(
    major: Int(TrailProtocolVersion.current.major),
    minor: Int(TrailProtocolVersion.current.minor)
)

private enum DeviceFrameAssetFailure: CaseIterable, CustomTestStringConvertible, Sendable {
    case wrongHeader
    case wrongLength
    case wrongDigest

    var expectedField: String {
        switch self {
        case .wrongHeader, .wrongLength: "asset.headers"
        case .wrongDigest: "asset.integrity"
        }
    }

    var testDescription: String {
        switch self {
        case .wrongHeader: "wrong response identity header"
        case .wrongLength: "wrong content length header"
        case .wrongDigest: "wrong body digest"
        }
    }
}

private actor DeviceFrameAPIStub: TrailCoreAPI.APIProtocol {
    private let assetFailure: DeviceFrameAssetFailure?
    private var descriptorInput: Operations.ResolveDeviceFrame.Input?
    private var assetInputs: [Operations.ReadDeviceFrameAsset.Input] = []

    init(assetFailure: DeviceFrameAssetFailure? = nil) {
        self.assetFailure = assetFailure
    }

    func resolveDeviceFrame(
        _ input: Operations.ResolveDeviceFrame.Input
    ) async throws -> Operations.ResolveDeviceFrame.Output {
        descriptorInput = input
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: deviceFrameProtocolText),
            body: .json(deviceFrameDescriptor())
        ))
    }

    func readDeviceFrameAsset(
        _ input: Operations.ReadDeviceFrameAsset.Input
    ) async throws -> Operations.ReadDeviceFrameAsset.Output {
        assetInputs.append(input)
        let returnedDeviceID = assetFailure == .wrongHeader
            ? "ios-simulator:other"
            : deviceFrameDeviceID
        let returnedLength = assetFailure == .wrongLength ? 4 : deviceFrameAssetData.count
        let returnedData = assetFailure == .wrongDigest ? Data([3, 2, 1]) : deviceFrameAssetData
        return .ok(.init(
            headers: .init(
                xTrailProtocolVersion: deviceFrameProtocolText,
                xTrailDeviceID: returnedDeviceID,
                xTrailFrameRevision: deviceFrameRevision,
                xTrailAssetSHA256: deviceFrameAssetSHA256,
                xTrailAssetContentType: .imagePng,
                contentLength: returnedLength
            ),
            body: .png(.init(returnedData))
        ))
    }

    func recordedDescriptorInput() -> Operations.ResolveDeviceFrame.Input? { descriptorInput }

    func recordedAssetInputs() -> [Operations.ReadDeviceFrameAsset.Input] { assetInputs }

    func getHealth(_ input: Operations.GetHealth.Input) async throws -> Operations.GetHealth.Output {
        _ = input
        throw UnexpectedDeviceFrameAPICall()
    }

    func getScreenInfo(_ input: Operations.GetScreenInfo.Input) async throws -> Operations.GetScreenInfo.Output {
        _ = input
        throw UnexpectedDeviceFrameAPICall()
    }

    func performInputAction(
        _ input: Operations.PerformInputAction.Input
    ) async throws -> Operations.PerformInputAction.Output {
        _ = input
        throw UnexpectedDeviceFrameAPICall()
    }

}

private struct UnexpectedDeviceFrameAPICall: Error {}

private func deviceFrameDescriptor() -> Components.Schemas.DeviceFrameDescriptor {
    .init(
        deviceId: deviceFrameDeviceID,
        sessionId: "session-device-frame",
        generation: 7,
        resolvedAtMonotonicNanoseconds: 900,
        sourceRevision: "fixture-frame-v1",
        revision: deviceFrameRevision,
        screenGeometry: .init(
            viewportInScreenPoints: .init(x: 0, y: 0, width: 100, height: 200),
            pixelSize: .init(width: 200, height: 400),
            scale: 2,
            orientation: .portrait,
            devicePhysicalOrientation: .portrait
        ),
        frameSize: .init(width: 240, height: 480),
        displayRect: .init(x: 20, y: 40, width: 200, height: 400),
        cornerRadii: .init(topLeft: 16, topRight: 16, bottomRight: 18, bottomLeft: 18),
        layers: [
            .init(
                role: .shellUnderlay,
                pixelSize: .init(width: 240, height: 480),
                sourceRect: .init(x: 0, y: 0, width: 240, height: 480),
                destinationRect: .init(x: 0, y: 0, width: 240, height: 480),
                contentType: .imagePng,
                sha256: deviceFrameAssetSHA256,
                byteCount: deviceFrameAssetData.count
            ),
        ],
        metadata: .init(
            protocolVersion: deviceFrameWireProtocol,
            correlationId: "corr-device-frame"
        )
    )
}
