import Testing
import TrailCoreAPI
@testable import TrailClient

@Suite("TrailClient device use wire (protocol 1.93)")
struct TrailClientDeviceUseWireTests {
    @Test("useDevice sends the device and maps the usage, failure code and clients")
    func useDeviceMapsReceipt() async throws {
        let api = DeviceUseAPIStub()
        let wire = CoreOpenAPIWire(api: api, requestedProtocol: .current)

        let receipt = try await wire.useDevice(deviceID: "ios-device:00008150-0001")

        let input = try #require(await api.recordedUseInput())
        #expect(input.headers.xTrailProtocolVersion == TrailProtocolVersion.current.description)
        let body: Components.Schemas.DeviceUseRequest = switch input.body {
        case let .json(body): body
        }
        #expect(body.deviceId == "ios-device:00008150-0001")
        #expect(receipt.deviceID == "ios-device:00008150-0001")
        #expect(receipt.usage.state == .failed)
        #expect(receipt.usage.requested)
        #expect(receipt.usage.activeOperations == 2)
        #expect(receipt.usage.failureCode == "device_not_ready")
        #expect(receipt.usage.clients == [DeviceUsageClient(kind: "cli", instanceID: "cli-1", name: "trail", active: false)])
        #expect(!receipt.usage.hasAgentOrCLIClient)
        #expect(receipt.metadata.protocolVersion == .current)
    }

    @Test("releaseDevice maps released to the receipt")
    func releaseDeviceMapsReceipt() async throws {
        let api = DeviceUseAPIStub()
        let wire = CoreOpenAPIWire(api: api, requestedProtocol: .current)

        let receipt = try await wire.releaseDevice(deviceID: "ios-device:00008150-0001")

        let input = try #require(await api.recordedReleaseInput())
        let body: Components.Schemas.DeviceUseReleaseRequest = switch input.body {
        case let .json(body): body
        }
        #expect(body.deviceId == "ios-device:00008150-0001")
        #expect(receipt.deviceID == "ios-device:00008150-0001")
        #expect(receipt.released)
    }

    @Test("A daemon error on useDevice surfaces as a TrailClientError with its code")
    func useDeviceErrorMaps() async throws {
        let api = DeviceUseAPIStub(failUse: true)
        let wire = CoreOpenAPIWire(api: api, requestedProtocol: .current)
        do {
            _ = try await wire.useDevice(deviceID: "ios-device:00008150-0001")
            Issue.record("Expected device_in_use.")
        } catch let error as TrailClientError {
            #expect(error.code == .deviceInUse)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }
}

private actor DeviceUseAPIStub: TrailCoreAPI.APIProtocol {
    private let failUse: Bool
    private var useInput: Operations.UseDevice.Input?
    private var releaseInput: Operations.ReleaseDevice.Input?
    private var calls = 0

    init(failUse: Bool = false) { self.failUse = failUse }

    private static var metadata: Components.Schemas.ResponseMetadata {
        .init(
            protocolVersion: .init(
                major: Int(TrailProtocolVersion.current.major),
                minor: Int(TrailProtocolVersion.current.minor)
            ),
            correlationId: "corr-device-use"
        )
    }

    func recordedUseInput() -> Operations.UseDevice.Input? { useInput }
    func recordedReleaseInput() -> Operations.ReleaseDevice.Input? { releaseInput }

    func restartDevice(
        _ input: Operations.RestartDevice.Input
    ) async throws -> Operations.RestartDevice.Output {
        _ = input
        throw UnexpectedDeviceUseAPICall()
    }

    func getScreenInfo(_ input: Operations.GetScreenInfo.Input) async throws -> Operations.GetScreenInfo.Output {
        _ = input
        throw UnexpectedDeviceUseAPICall()
    }

    func performInputAction(
        _ input: Operations.PerformInputAction.Input
    ) async throws -> Operations.PerformInputAction.Output {
        _ = input
        throw UnexpectedDeviceUseAPICall()
    }

    func getHealth(_ input: Operations.GetHealth.Input) async throws -> Operations.GetHealth.Output {
        _ = input
        throw UnexpectedDeviceUseAPICall()
    }

    func useDevice(
        _ input: Operations.UseDevice.Input
    ) async throws -> Operations.UseDevice.Output {
        calls += 1
        useInput = input
        let body: Components.Schemas.DeviceUseRequest = switch input.body {
        case let .json(body): body
        }
        let headers = Operations.UseDevice.Output.Ok.Headers(
            xTrailProtocolVersion: TrailProtocolVersion.current.description
        )
        if failUse {
            return .default(statusCode: 409, .init(
                headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
                body: .json(.init(
                    ok: false,
                    error: .init(
                        code: .deviceInUse,
                        message: "In use.",
                        retryable: false,
                        correlationId: "corr-device-use",
                        details: [],
                        causes: []
                    )
                ))
            ))
        }
        return .ok(.init(
            headers: headers,
            body: .json(.init(
                deviceId: body.deviceId,
                usage: .init(
                    state: .failed,
                    requested: true,
                    activeOperations: 2,
                    failureCode: .deviceNotReady,
                    clients: [.init(kind: .cli, instanceId: "cli-1", name: "trail", active: false)]
                ),
                metadata: Self.metadata
            ))
        ))
    }

    func releaseDevice(
        _ input: Operations.ReleaseDevice.Input
    ) async throws -> Operations.ReleaseDevice.Output {
        calls += 1
        releaseInput = input
        let body: Components.Schemas.DeviceUseReleaseRequest = switch input.body {
        case let .json(body): body
        }
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
            body: .json(.init(deviceId: body.deviceId, released: true, metadata: Self.metadata))
        ))
    }
}

private struct UnexpectedDeviceUseAPICall: Error {}
