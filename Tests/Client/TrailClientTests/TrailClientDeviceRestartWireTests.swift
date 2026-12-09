import Testing
import TrailCoreAPI
@testable import TrailClient

@Suite("TrailClient device-restart wire")
struct TrailClientDeviceRestartWireTests {
    @Test("Device restart sends the current protocol and maps the restarted descriptor")
    func deviceRestartMapsRequestAndReceipt() async throws {
        let api = DeviceRestartAPIStub()
        let wire = CoreOpenAPIWire(api: api, requestedProtocol: .current)

        let receipt = try await wire.restartDevice(deviceID: restartDeviceID)

        let input = try #require(await api.recordedInput())
        #expect(input.headers.xTrailProtocolVersion == TrailProtocolVersion.current.description)
        let body: Components.Schemas.DeviceRestartRequest = switch input.body {
        case let .json(body): body
        }
        #expect(body.deviceId == restartDeviceID)
        #expect(receipt.device.deviceID == restartDeviceID)
        #expect(receipt.device.observedState == .started)
        #expect(receipt.device.bootIdentity == "new-boot")
        #expect(!receipt.wasStopped)
        #expect(receipt.metadata.protocolVersion == .current)
    }
}

private let restartDeviceID = "ios-simulator:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

private actor DeviceRestartAPIStub: TrailCoreAPI.APIProtocol {
    private var input: Operations.RestartDevice.Input?

    func restartDevice(
        _ input: Operations.RestartDevice.Input
    ) async throws -> Operations.RestartDevice.Output {
        self.input = input
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
            body: .json(.init(
                device: .init(
                    deviceId: restartDeviceID,
                    reference: "a1b2c3d4",
                    platform: .ios,
                    environment: .simulator,
                    name: "iPhone Test",
                    runtime: "iOS Test",
                    observedState: .started,
                    bootIdentity: "new-boot",
                    sessionReadiness: .ready,
                    observedMonotonicNanoseconds: 43
                ),
                wasStopped: false,
                metadata: .init(
                    protocolVersion: .init(
                        major: Int(TrailProtocolVersion.current.major),
                        minor: Int(TrailProtocolVersion.current.minor)
                    ),
                    correlationId: "corr-device-restart"
                )
            ))
        ))
    }

    func recordedInput() -> Operations.RestartDevice.Input? { input }

    func getHealth(_ input: Operations.GetHealth.Input) async throws -> Operations.GetHealth.Output {
        _ = input
        throw UnexpectedDeviceRestartAPICall()
    }

    func getScreenInfo(_ input: Operations.GetScreenInfo.Input) async throws -> Operations.GetScreenInfo.Output {
        _ = input
        throw UnexpectedDeviceRestartAPICall()
    }

    func performInputAction(
        _ input: Operations.PerformInputAction.Input
    ) async throws -> Operations.PerformInputAction.Output {
        _ = input
        throw UnexpectedDeviceRestartAPICall()
    }

}

private struct UnexpectedDeviceRestartAPICall: Error {}
