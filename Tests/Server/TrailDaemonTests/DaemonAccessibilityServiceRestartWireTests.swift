import Foundation
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailDaemon

@Suite("Daemon accessibility service restart wire", .timeLimit(.minutes(1)))
struct DaemonAccessibilityServiceRestartWireTests {

    @Test("a device whose provider has no service to restart answers capability_unavailable")
    func unavailableWithoutAService() async throws {
        let (application, handler, deviceID) = try Self.fixture()

        let output = try await handler.restartAccessibilityService(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(deviceId: deviceID, clientKind: .test, clientInstanceId: "restart-wire"))
        ))

        guard case let .default(_, response) = output else {
            Issue.record("Expected capability_unavailable")
            return
        }
        #expect(try response.body.json.error.code == .capabilityUnavailable)
        _ = await (await application.beginShutdown()).value
    }

    private static func fixture() throws -> (DaemonApplication, DaemonOpenAPIHandler, String) {
        let device = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "restart-wire"),
            platform: .iOS,
            environment: .simulator,
            name: "Restart iPhone",
            runtime: "iOS Test",
            observedState: .started,
            bootIdentity: "restart-wire-boot",
            observedMonotonicNanoseconds: 100
        )
        let service = try DaemonRuntimeService(
            daemonBootID: "daemon-restart-wire",
            adapters: [FakeSessionAdapter(devices: [device])]
        )
        let application = DaemonApplication(runtimeService: service)
        return (application, DaemonOpenAPIHandler(application: application), device.deviceID.rawValue)
    }
}
