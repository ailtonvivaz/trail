import Testing
import TrailCoreAPI
@testable import TrailClient

@Suite("TrailClient device-start wire")
struct TrailClientDeviceStartWireTests {
    @Test("Device start sends the protocol and maps the refreshed descriptor")
    func mapsStartRequestAndReceipt() async throws {
        let api = DeviceStartAPIStub()
        let wire = CoreOpenAPIWire(api: api, requestedProtocol: .current)

        let receipt = try await wire.startDevice(deviceID: startDeviceID, coldBoot: true)

        let input = try #require(await api.recordedInput())
        #expect(input.headers.xTrailProtocolVersion == TrailProtocolVersion.current.description)
        let body: Components.Schemas.DeviceStartRequest = switch input.body {
        case let .json(body): body
        }
        #expect(body.deviceId == startDeviceID)
        #expect(body.coldBoot == true)
        #expect(receipt.device.deviceID == startDeviceID)
        #expect(receipt.device.observedState == .started)
        #expect(!receipt.alreadyStarted)
        #expect(receipt.metadata.protocolVersion == .current)
    }
}

private let startDeviceID = "ios-simulator:11111111-2222-3333-4444-555555555555"

private actor DeviceStartAPIStub: TrailCoreAPI.APIProtocol {
    private var input: Operations.StartDevice.Input?

    func startDevice(
        _ input: Operations.StartDevice.Input
    ) async throws -> Operations.StartDevice.Output {
        self.input = input
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
            body: .json(.init(
                device: .init(
                    deviceId: startDeviceID,
                    reference: "a1b2c3d4",
                    platform: .ios,
                    environment: .simulator,
                    name: "iPhone Test",
                    runtime: "iOS Test",
                    observedState: .started,
                    bootIdentity: "boot-started",
                    sessionReadiness: .ready,
                    observedMonotonicNanoseconds: 42
                ),
                alreadyStarted: false,
                metadata: .init(
                    protocolVersion: .init(
                        major: Int(TrailProtocolVersion.current.major),
                        minor: Int(TrailProtocolVersion.current.minor)
                    ),
                    correlationId: "corr-device-start"
                )
            ))
        ))
    }

    func recordedInput() -> Operations.StartDevice.Input? { input }

    func getHealth(_ input: Operations.GetHealth.Input) async throws -> Operations.GetHealth.Output {
        _ = input
        throw UnexpectedDeviceStartAPICall()
    }

    func getScreenInfo(_ input: Operations.GetScreenInfo.Input) async throws -> Operations.GetScreenInfo.Output {
        _ = input
        throw UnexpectedDeviceStartAPICall()
    }

    func performInputAction(
        _ input: Operations.PerformInputAction.Input
    ) async throws -> Operations.PerformInputAction.Output {
        _ = input
        throw UnexpectedDeviceStartAPICall()
    }

}

private struct UnexpectedDeviceStartAPICall: Error {}
