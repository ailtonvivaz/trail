import Foundation
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailDaemon

@Suite("Daemon rotation lock wire (protocol 1.85)", .timeLimit(.minutes(1)))
struct DaemonRotationLockWireTests {

    @Test("a device without a rotation lock answers capability_unavailable")
    func unavailableOnADeviceWithoutALock() async throws {
        let (application, handler, deviceID) = try Self.fixture()

        let output = try await handler.getDeviceRotationLock(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(deviceId: deviceID, clientKind: .test, clientInstanceId: "rotation-wire"))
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
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "rotation-wire"),
            platform: .iOS,
            environment: .simulator,
            name: "Rotation iPhone",
            runtime: "iOS Test",
            observedState: .started,
            bootIdentity: "rotation-wire-boot",
            observedMonotonicNanoseconds: 100
        )
        let service = try DaemonRuntimeService(
            daemonBootID: "daemon-rotation-wire",
            adapters: [FakeSessionAdapter(devices: [device])]
        )
        let application = DaemonApplication(runtimeService: service)
        return (application, DaemonOpenAPIHandler(application: application), device.deviceID.rawValue)
    }
}
