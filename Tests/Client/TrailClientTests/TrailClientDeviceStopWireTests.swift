import Testing
import TrailCoreAPI
@testable import TrailClient

@Suite("TrailClient device-stop wire")
struct TrailClientDeviceStopWireTests {
    @Test("Device stop sends the protocol and maps the confirmed descriptor")
    func deviceStopMapsRequestAndReceipt() async throws {
        let api = DeviceStopAPIStub()
        let wire = CoreOpenAPIWire(api: api, requestedProtocol: .current)

        let receipt = try await wire.stopDevice(deviceID: stopDeviceID)

        let input = try #require(await api.recordedInput())
        #expect(input.headers.xTrailProtocolVersion == TrailProtocolVersion.current.description)
        let body: Components.Schemas.DeviceStopRequest = switch input.body {
        case let .json(body): body
        }
        #expect(body.deviceId == stopDeviceID)
        #expect(receipt.device.deviceID == stopDeviceID)
        #expect(receipt.device.observedState == .stopped)
        #expect(!receipt.alreadyStopped)
        #expect(receipt.metadata.protocolVersion == .current)
    }
}

private let stopDeviceID = "ios-simulator:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

private actor DeviceStopAPIStub: TrailCoreAPI.APIProtocol {
    private var input: Operations.StopDevice.Input?

    func stopDevice(
        _ input: Operations.StopDevice.Input
    ) async throws -> Operations.StopDevice.Output {
        self.input = input
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
            body: .json(.init(
                device: .init(
                    deviceId: stopDeviceID,
                    reference: "a1b2c3d4",
                    platform: .ios,
                    environment: .simulator,
                    name: "iPhone Test",
                    runtime: "iOS Test",
                    observedState: .stopped,
                    sessionReadiness: .notProbed,
                    observedMonotonicNanoseconds: 43
                ),
                alreadyStopped: false,
                metadata: .init(
                    protocolVersion: .init(
                        major: Int(TrailProtocolVersion.current.major),
                        minor: Int(TrailProtocolVersion.current.minor)
                    ),
                    correlationId: "corr-device-stop"
                )
            ))
        ))
    }

    func recordedInput() -> Operations.StopDevice.Input? { input }

    func getHealth(_ input: Operations.GetHealth.Input) async throws -> Operations.GetHealth.Output {
        _ = input
        throw UnexpectedDeviceStopAPICall()
    }

    func getScreenInfo(_ input: Operations.GetScreenInfo.Input) async throws -> Operations.GetScreenInfo.Output {
        _ = input
        throw UnexpectedDeviceStopAPICall()
    }

    func performInputAction(
        _ input: Operations.PerformInputAction.Input
    ) async throws -> Operations.PerformInputAction.Output {
        _ = input
        throw UnexpectedDeviceStopAPICall()
    }

}

private struct UnexpectedDeviceStopAPICall: Error {}
